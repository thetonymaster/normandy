defmodule Normandy.Agents.BaseAgent.Handlers do
  @moduledoc false
  # BaseAgent's turn engine: admission, the Turn.Driver handler sets (non-streaming and
  # streaming), the LLM call with retry, breaker and spans, tool dispatch, output
  # conversion, validation and guardrails. `Normandy.Agents.BaseAgent` is the public
  # facade over it (`run/3`, `stream/3`, `get_response/2`, `admit/3`); `Turn.Server`,
  # `ConfigTemplate`, `Normandy.Telemetry.RunUsage` and the hook glue use the functions
  # marked `@doc false` here.

  require Logger

  alias Normandy.Agents.BaseAgent
  alias Normandy.Agents.BaseAgent.InitOptions
  alias Normandy.Agents.BaseAgent.Prompt
  alias Normandy.Agents.BaseAgentConfig
  alias Normandy.Agents.BaseAgentOutputSchema
  alias Normandy.Agents.ToolCallResponse
  alias Normandy.Agents.ValidationMiddleware
  alias Normandy.Behaviours.Config
  alias Normandy.Components.AgentMemory
  alias Normandy.Components.BaseIOSchema
  alias Normandy.Components.ContentBlock.Describe
  alias Normandy.Components.Message
  alias Normandy.Components.StreamEvent
  alias Normandy.Components.StreamProcessor
  alias Normandy.Components.ToolCall
  alias Normandy.Guardrails.ViolationError
  alias Normandy.Hooks.BaseAgentGlue
  alias Normandy.Hooks.Handlers, as: HookHandlers
  alias Normandy.LLM.Call
  alias Normandy.LLM.ClaudioAdapter
  alias Normandy.LLM.Json.RetryFeedback
  alias Normandy.LLM.ParseFailure
  alias Normandy.LLM.Request, as: LLMRequest
  alias Normandy.LLM.Response
  alias Normandy.LLMError
  alias Normandy.Resilience.CircuitBreaker
  alias Normandy.Resilience.Retry

  alias Normandy.Agents.Dispatch
  alias Normandy.Agents.Turn
  alias Normandy.Agents.Turn.Driver
  alias Normandy.Telemetry.Metadata
  alias Normandy.Telemetry.Provider
  alias Normandy.Telemetry.Request
  alias Normandy.Telemetry.RunUsage
  alias Normandy.Telemetry.Span
  alias Normandy.Telemetry.Usage
  alias Normandy.Tools.Executor

  @doc false
  # BaseAgent.run!/3's turn inside its run span; returns {config, output}.
  @spec run(BaseAgentConfig.t(), term()) :: {BaseAgentConfig.t(), term()}
  def run(%BaseAgentConfig{} = config, user_input) do
    metadata = Metadata.run(config)

    # run_turn/3 runs the tool loop when the agent has tools (turn_response_model/1).
    with_agent_run_span(config, metadata, fn ->
      run_usage = RunUsage.new()
      {result, final_state} = run_turn(config, user_input, run_usage)
      {result, Map.merge(metadata, Metadata.run_stop(final_state, run_usage))}
    end)
  end

  @doc false
  # BaseAgent.stream/3's turn inside its run span; returns {config, output}.
  @spec stream(BaseAgentConfig.t(), term(), (StreamEvent.t() -> any())) ::
          {BaseAgentConfig.t(), term()}
  def stream(%BaseAgentConfig{} = config, user_input, callback) do
    metadata = Metadata.run(config)

    with_agent_run_span(config, metadata, fn ->
      run_usage = RunUsage.new()
      {result, final_state} = run_stream_turn(config, user_input, callback, run_usage)
      {result, Map.merge(metadata, Metadata.run_stop(final_state, run_usage))}
    end)
  end

  @doc false
  # BaseAgent.get_response/2: one LLM request in an llm_call span with no run around it.
  @spec get_response(BaseAgentConfig.t(), struct() | nil) :: struct()
  def get_response(%BaseAgentConfig{} = config, response_model) do
    llm_metadata =
      %{model: config.model, agent_name: config.name}
      |> Map.merge(Metadata.ids(config))
      |> Map.merge(
        Provider.request_metadata(config,
          stream: false,
          response_model: Prompt.call_model(response_model, config),
          output_format: Prompt.output_format(response_model, config),
          tools?: BaseAgent.has_tools?(config)
        )
      )

    with_llm_call_span(config, llm_metadata, nil, fn ->
      tracker = request_tracker(config)

      {response, usage, meta} =
        get_response_with_usage(config, response_model, request_tracker: tracker)

      tool_calls = Map.get(response, :tool_calls) || []

      stop_metadata =
        llm_metadata
        |> Map.merge(%{has_tool_calls: tool_calls != [], tool_call_count: length(tool_calls)})
        |> llm_stop_metadata(usage, meta, tracker)

      {response, stop_metadata}
    end)
  end

  @doc false
  def admit_with(config, guards, value, context) do
    case Normandy.Guardrails.run(guards, value, context) do
      {:ok, _value} ->
        emit_guardrail_decision(:admit, config, guards, [])
        :ok

      {:error, violations} ->
        emit_guardrail_violation(:input, config, guards, violations)
        emit_guardrail_decision(decision_outcome(violations), config, guards, violations)
        {:block, violations}
    end
  end

  @spec get_response_with_usage(BaseAgentConfig.t(), struct() | nil, keyword()) ::
          {struct(), map() | nil, map()}
  defp get_response_with_usage(
         %BaseAgentConfig{} = config,
         response_model,
         extra_opts
       ) do
    response_model = Prompt.call_model(response_model, config)
    prompt = Prompt.parts(config, response_model)
    tool_schemas = Prompt.tool_schemas(config)

    # Thinking is valid only under the system prompt, tools and model that produced
    # it (a context provider, a tool change or a
    # model change can change them), so stale thinking is left out and this call's
    # response is stamped.
    prefix_key =
      &ToolCallResponse.prefix_key(LLMRequest.system_prompt(prompt), tool_schemas, &1)

    request = %Normandy.LLM.Request{
      model: config.model,
      system: prompt.system,
      output_schema_prompt: prompt.output_schema_prompt,
      context_prompt: prompt.context_prompt,
      messages:
        config.memory
        |> AgentMemory.request_messages_for(prefix_key.(config.model))
        |> with_reask_feedback(config, Keyword.get(extra_opts, :reask)),
      response_model: response_model,
      output_format: Prompt.output_format(response_model, config),
      temperature: config.temperature,
      max_tokens: config.max_tokens,
      tools: tool_schemas,
      mcp_servers: config.mcp_servers,
      task_budget_remaining: Keyword.get(extra_opts, :task_budget_remaining),
      tool_choice: Keyword.get(extra_opts, :tool_choice)
    }

    # How many times the adapter re-asks after a response that does not parse.
    json_retries = if config.enable_json_retry, do: config.json_retry_max_attempts, else: 0

    # Numbers the provider requests of this call; every caller passes the tracker of
    # its llm_call span.
    tracker = Keyword.fetch!(extra_opts, :request_tracker)

    call_opts = [json_retries: json_retries, request_tracker: tracker]

    {response, usage, meta} =
      config
      |> call_llm_with_resilience(request, call_opts)
      |> reask_broken_constraints(config, request, call_opts, json_retries)

    # After a server-side fallback the thinking kept is the fallback model's.
    produced_by = Map.get(meta, :fallback_model) || config.model

    {response
     |> stamp_prefix(prefix_key.(produced_by))
     |> stamp_estimate(prompt, tool_schemas, config.memory), usage, meta}
  end

  # AX-18: an answer that parses but breaks a constraint the API does not enforce (a
  # pattern, a length, a range) is re-asked with the validation errors, like a parse
  # failure, `retries` times at most; the last answer then goes to the turn, whose
  # validation fails it. Only a call whose answer is the output schema itself: a chat
  # answer (its blank-answer rules) and a tool-loop answer are the turn's to check. Each
  # retry augments the original request and its usage is added to the call's. A re-ask
  # makes no JSON parse retries of its own: with json_retry_max_attempts N, a call makes
  # at most N parse re-asks (the first answer, ClaudioAdapter's legacy path), then N
  # constraint re-asks, 2N + 1 calls, never their product.
  defp reask_broken_constraints(result, _config, _request, _opts, retries) when retries <= 0,
    do: result

  defp reask_broken_constraints({response, usage, _meta} = result, config, request, opts, retries) do
    with true <- constrained_answer?(response, request, config),
         {:error, errors} <- ValidationMiddleware.validate_output(config, response) do
      content = BaseIOSchema.to_json(response)

      retry = %{
        request
        | messages: constraint_feedback(request.messages, errors, content, response)
      }

      {response2, usage2, meta2} =
        call_llm_with_resilience(config, retry, Keyword.put(opts, :json_retries, 0))

      reask_broken_constraints(
        {response2, Usage.sum(usage, usage2), meta2},
        config,
        request,
        opts,
        retries - 1
      )
    else
      _valid_or_unchecked -> result
    end
  end

  # AX-18: a tool-loop answer the turn rejected is asked again with the validation errors,
  # as a user message after the conversation (RetryFeedback, the direct re-ask's text),
  # in this request only: memory never holds the rejected answer or the feedback.
  defp with_reask_feedback(messages, _config, nil), do: messages

  defp with_reask_feedback(messages, config, %{response: response, error: error}),
    do: constraint_feedback(messages, error.errors, rejected_text(response), config.output_schema)

  # The constraint errors, the rejected answer and the schema, as a user message after
  # `messages`: the one feedback both re-asks send.
  defp constraint_feedback(messages, errors, content, schema) do
    feedback = RetryFeedback.build({:output_constraints, errors, content}, content, schema)
    RetryFeedback.augment_messages(messages, feedback)
  end

  defp rejected_text(%ToolCallResponse{content: text}) when is_binary(text), do: text
  defp rejected_text(response), do: BaseIOSchema.to_json(response)

  @doc false
  # The Turn a run/3 or Turn.Server turn starts from (the loop's response model, the
  # output schema and the re-ask budget), with the config it runs with: a nil output
  # schema becomes the default chat schema first, so no shell builds a turn without it.
  @spec new_turn(BaseAgentConfig.t()) :: {BaseAgentConfig.t(), Turn.State.t()}
  def new_turn(%BaseAgentConfig{} = config) do
    config = with_default_output_schema(config)

    {config,
     Turn.new(
       max_iterations: config.max_tool_iterations,
       response_model: turn_response_model(config),
       output_schema: config.output_schema,
       max_constraint_reasks: constraint_reasks(config)
     )}
  end

  # A streamed answer is the accumulated message map, never the output schema, so the
  # core always converts it (Turn.convert_needed?/1).
  @streamed_message :streamed_message

  @doc false
  # stream/3's Turn: the streamed message as response model and no re-asks, with the
  # default output schema applied as new_turn/1 applies it.
  @spec new_stream_turn(BaseAgentConfig.t()) :: {BaseAgentConfig.t(), Turn.State.t()}
  def new_stream_turn(%BaseAgentConfig{} = config) do
    config = with_default_output_schema(config)

    {config,
     Turn.new(
       max_iterations: config.max_tool_iterations,
       response_model: @streamed_message,
       output_schema: config.output_schema
     )}
  end

  @doc false
  # The core's re-ask budget for a turn (Turn.new/1 :max_constraint_reasks, AX-18): the
  # JSON retry budget, for a tool-loop turn only. A call made for the output schema itself
  # is re-asked inside the call (reask_broken_constraints/5), so its turn gets none.
  @spec constraint_reasks(BaseAgentConfig.t()) :: non_neg_integer()
  def constraint_reasks(%BaseAgentConfig{} = config) do
    if config.enable_json_retry and match?(%ToolCallResponse{}, turn_response_model(config)),
      do: config.json_retry_max_attempts,
      else: 0
  end

  # A call made for the output schema itself (not a tool-loop call, even one whose client
  # answers with the output schema's struct) that returned it.
  defp constrained_answer?(%{chat_message: _}, _request, _config), do: false

  defp constrained_answer?(%mod{}, %{response_model: %mod{}}, %{output_schema: %mod{}}),
    do: true

  defp constrained_answer?(_response, _request, _config), do: false

  defp stamp_prefix(%ToolCallResponse{} = response, prefix_key),
    do: %{response | prefix_key: prefix_key}

  defp stamp_prefix(response, _prefix_key), do: response

  # AX-12: the estimate of the request sent beside the size the client reported for it.
  defp stamp_estimate(%ToolCallResponse{} = response, prompt, tool_schemas, memory),
    do: %{
      response
      | estimated_input_tokens: Prompt.estimate_request(prompt, tool_schemas, memory)
    }

  defp stamp_estimate(response, _prompt, _tool_schemas, _memory), do: response

  # AX-12: the size of the request one attempt sent, from that attempt's own usage, taken
  # before retry_billed/2 adds failed attempts' billed usage to the outcome. A client that
  # sets input_tokens itself (ClaudioAdapter) keeps its own; a custom Model reports only
  # Response.usage.
  defp with_request_size(
         {:ok,
          %Normandy.LLM.Response{content: %ToolCallResponse{input_tokens: nil} = content} =
            response}
       ),
       do:
         {:ok,
          %{
            response
            | content: %{content | input_tokens: Usage.request_input_tokens(response.usage)}
          }}

  defp with_request_size(result), do: result

  # Private helper to call LLM with retry and circuit breaker protection.
  # The call returns {:ok, %Response{}} | {:error, %LLMError{}} (Normandy.LLM.Call),
  # which is Retry's and CircuitBreaker's contract, so returned API errors are retried
  # (when the adapter marked them retryable?) and counted, exactly like raises.
  @spec call_llm_with_resilience(BaseAgentConfig.t(), Normandy.LLM.Request.t(), keyword()) ::
          {struct() | String.t(), map() | nil, map()}
  defp call_llm_with_resilience(config, request, opts) do
    tracker = Keyword.get(opts, :request_tracker)

    llm_call = fn ->
      Request.note_call(tracker)
      config.client |> Call.converse(request, opts) |> with_request_size()
    end

    case with_resilience(config, llm_call) do
      {:ok, %Normandy.LLM.Response{content: content, usage: usage, meta: meta}} ->
        {content, usage, meta}

      # Retry gave up: {last_error, attempts, errors}. The integer guard keeps
      # {:exception, error, stacktrace} (also a 3-tuple) out of this clause.
      {:error, {reason, attempts, errors}} when is_integer(attempts) and is_list(errors) ->
        raise_llm_call_error(reason)

      {:error, reason} ->
        raise_llm_call_error(reason)
    end
  end

  # Retry (config.retry) inside the shared circuit breaker (BaseAgentConfig.circuit_breaker_key/1),
  # each only when configured. `may_retry?` is checked before each retry on top of the
  # retry_if policy; streaming uses it to stop once output reached the caller.
  defp with_resilience(config, call, may_retry? \\ fn -> true end) do
    retryable_call =
      if config.retry do
        retry_opts = retry_options(config.retry, may_retry?)
        fn -> retry_billed(call, retry_opts) end
      else
        call
      end

    case BaseAgentConfig.circuit_breaker_key(config) do
      nil -> retryable_call.()
      key -> CircuitBreaker.run(key, retryable_call, failure_if: &endpoint_failure?/1)
    end
  end

  # A failed attempt that billed tokens (one a custom retry_if retries: :max_tokens,
  # :invalid_output) still cost them, but Retry's outcome is the last attempt's. The failed
  # attempts' usage is summed into it, so the llm_call span and the run totals count every
  # attempt. A final raise (`{:exception, ...}`) is re-raised as it is: it has no usage to
  # carry the earlier attempts' tokens.
  defp retry_billed(call, retry_opts) do
    case Retry.run(call, retry_opts) do
      {:ok, result, failed} ->
        {:ok, add_billed(result, billed_usage(failed))}

      {:error, {%LLMError{} = last, attempts, errors}} ->
        {:error, {put_billed(last, billed_usage(errors)), attempts, errors}}

      {:error, _reason} = error ->
        error
    end
  end

  defp put_billed(error, nil), do: error

  defp put_billed(error, billed),
    do: %{error | usage: billed, usage_counts: Usage.normalize(billed)}

  defp billed_usage(errors) do
    for %LLMError{usage: usage} <- errors, usage != nil, reduce: nil do
      sum -> Usage.sum(sum, usage)
    end
  end

  defp add_billed(result, nil), do: result

  defp add_billed(%{} = result, billed),
    do: Map.update(result, :usage, billed, &Usage.sum(billed, &1))

  defp retry_options(retry_options, may_retry?) do
    retry_options
    |> with_default_retry_if()
    |> Keyword.update!(:retry_if, &fn result -> may_retry?.() and &1.(result) end)
  end

  defp with_default_retry_if(retry_options) do
    if Keyword.has_key?(retry_options, :retry_if),
      do: retry_options,
      else: Keyword.put(retry_options, :retry_if, &default_retry_if/1)
  end

  defp default_retry_if({:error, %LLMError{retryable?: retryable?}}), do: retryable?

  defp default_retry_if({:error, {:exception, _, _}}), do: true

  defp default_retry_if({:error, :open}), do: false

  defp default_retry_if(_), do: false

  # Which failed LLM calls count against the shared circuit breaker: only those that say
  # the endpoint is unhealthy. A request the provider rejected, output that did not parse,
  # or a raise, exit or throw from the caller's own code (a stream callback, a guardrail)
  # must not open a breaker every agent on that model shares (decision 20).
  @endpoint_failure_types [:rate_limit, :overloaded, :server, :transport, :stream]

  defp endpoint_failure?({:error, reason}), do: endpoint_reason?(reason)

  # Retry gave up: {last_error, attempts, errors}.
  defp endpoint_reason?({last_error, attempts, errors})
       when is_integer(attempts) and is_list(errors),
       do: endpoint_reason?(last_error)

  defp endpoint_reason?(%LLMError{type: type, retryable?: retryable?}),
    do: retryable? or type in @endpoint_failure_types

  defp endpoint_reason?({:exception, %LLMError{} = error}), do: endpoint_reason?(error)

  defp endpoint_reason?({:exception, %LLMError{} = error, _stacktrace}),
    do: endpoint_reason?(error)

  defp endpoint_reason?(_caller_side), do: false

  # ── Turn FSM production interpreter (Phase 1c, non-streaming) ────────────────
  #
  # Synchronous shell that drives the pure `Normandy.Agents.Turn` core to a stop,
  # threading the running %BaseAgentConfig{} (the memory accumulator) alongside
  # the FSM state and performing each effect via the existing BaseAgent helpers.
  # Returns {config, final_response}. Input validation + guardrails + memory init
  # are admission control performed before :start (they raise on failure, as the
  # pre-FSM loop did). Order: schema validation, on_prompt hooks (a rewrite is
  # re-validated), then input guardrails. LLM failures raise inside the :call_llm handler
  # (parity: exceptions propagate out of run!/3; run/3 returns the domain ones), so the
  # FSM's :failed path is only reached on an unexpected event-sequencing bug.

  @spec run_turn(BaseAgentConfig.t(), struct() | map() | nil, RunUsage.t()) ::
          {{BaseAgentConfig.t(), struct()}, Turn.State.t()}
  defp run_turn(config, user_input, run_usage) do
    {config, state} = config |> admit_turn_input(user_input) |> new_turn()

    {config, final_state} = drive_turn(config, state, run_usage)
    {{config, final_state.final_response}, final_state}
  end

  # The config a turn runs with. An output schema left nil (set after init/1, or from a
  # hand-built config template) is the default chat schema, as init/1 makes it; applied
  # by new_turn/1 and new_stream_turn/1, the only places a shell builds a turn.
  defp with_default_output_schema(%BaseAgentConfig{output_schema: nil} = config),
    do: %{config | output_schema: %BaseAgentOutputSchema{}}

  defp with_default_output_schema(%BaseAgentConfig{} = config), do: config

  @doc false
  # The tool-loop response model for an agent with tools or MCP servers: an MCP
  # connector's turn (mcp_tool_use blocks, a pause_turn) needs the loop's response
  # shape and replay even when the agent has no tools of its own.
  def turn_response_model(config) do
    if BaseAgent.has_tools?(config) or Map.get(config, :mcp_servers) not in [nil, []] do
      %Normandy.Agents.ToolCallResponse{}
    else
      config.output_schema
    end
  end

  @doc false
  def admit_turn_input(config, nil), do: config

  def admit_turn_input(config, user_input),
    do: begin_turn(config, admit_input!(config, user_input))

  @doc false
  # Admission without the memory append, so Turn.Server can admit a turn's input before
  # it repairs an interrupted batch: schema validation, on_prompt hooks on the validated
  # input, validation of a rewritten input, input guardrails. Raises
  # Normandy.Schema.ValidationError, Normandy.HookHaltError or
  # Normandy.Guardrails.ViolationError; returns the admitted input.
  @spec admit_input!(BaseAgentConfig.t(), term()) :: term()
  def admit_input!(_config, nil), do: nil

  def admit_input!(config, user_input) do
    validated = validate_turn_input!(config, user_input)

    # A rewrite is validated like a caller's input: a plain map or another struct is
    # cast and checked against the input schema; a value already of the schema's struct
    # is trusted, as a caller's is (ValidationMiddleware.validate_input/2).
    admitted =
      case BaseAgentGlue.prompt!(config, validated) do
        ^validated -> validated
        rewritten -> validate_turn_input!(config, rewritten)
      end

    run_input_guardrails!(config, admitted)
    admitted
  end

  @doc false
  # Starts the turn in memory with an admitted input.
  @spec begin_turn(BaseAgentConfig.t(), term()) :: BaseAgentConfig.t()
  def begin_turn(config, nil), do: config

  def begin_turn(config, admitted) do
    updated_memory =
      config.memory
      |> AgentMemory.initialize_turn()
      |> AgentMemory.add_message("user", admitted)

    config
    |> Map.put(:current_user_input, admitted)
    |> Map.put(:memory, updated_memory)
  end

  defp validate_turn_input!(config, user_input) do
    case ValidationMiddleware.validate_input(config, user_input) do
      {:ok, validated} ->
        validated || user_input

      {:error, errors} ->
        raise Normandy.Schema.ValidationError,
          message: "Agent input validation failed",
          errors: errors,
          details: ValidationMiddleware.error_message(errors)
    end
  end

  defp drive_turn(%BaseAgentConfig{} = config, %Turn.State{} = state, run_usage) do
    handlers = non_streaming_handlers() |> with_run_usage(run_usage) |> HookHandlers.wrap(config)
    Driver.drive(state, handlers, config)
  end

  # Puts the run's usage accumulator on every call request, where with_llm_call_span/4
  # finds it, and lets validate mark an answer taken from the tool round on it
  # (validate_marking_answer/4) (Normandy.Telemetry.RunUsage).
  defp with_run_usage(
         %Driver.Handlers{call_llm: call_llm, validate: validate} = handlers,
         run_usage
       ) do
    %{
      handlers
      | call_llm: fn config, state, request ->
          call_llm.(config, state, Map.put(request, :run_usage, run_usage))
        end,
        validate: fn config, value ->
          validate_marking_answer(validate, config, value, run_usage)
        end
    }
  end

  @doc false
  # Runs a validate handler and marks the run's answer_source :tool_round on
  # `run_usage` (Normandy.Telemetry.RunUsage) when it turned a blank chat answer into a
  # non-blank one. Only chat_answer/2 does that, and only in validate_turn_output/2
  # (convert_final_text/3 leaves a blank chat answer for it), so the comparison is the
  # substitution itself. Used by run/3, stream/3 and Turn.Server.
  @spec validate_marking_answer(
          (map(), term() -> term()),
          map(),
          term(),
          :counters.counters_ref() | nil
        ) :: term()
  def validate_marking_answer(validate, config, value, run_usage) do
    validated = validate.(config, value)

    with %{chat_message: before} <- value,
         %{chat_message: answer} <- validated,
         true <- blank_answer?(before) and not blank_answer?(answer) do
      RunUsage.mark_tool_round_answer(run_usage)
    end

    validated
  end

  @doc false
  def non_streaming_handlers do
    %Driver.Handlers{
      call_llm: &call_turn_llm/3,
      dispatch_tools: &__MODULE__.dispatch_turn_tools/2,
      convert: &convert_turn_output/3,
      validate: &validate_turn_output/2,
      guard: &run_output_guardrails/2,
      append: fn config, role, content ->
        Map.put(config, :memory, AgentMemory.add_message(config.memory, role, content))
      end,
      compact: &compact_turn_memory/3,
      emit: &emit_turn_event/3
    }
  end

  # Effect handlers ────────────────────────────────────────────────────────────

  # Task budget (client.options[:task_budget]): before any in-turn compaction the
  # server tracks the countdown, so only `total` goes out. After compaction removed
  # messages, the server can no longer count them: send
  # remaining = total - this turn's tokens removed (gross), the same value on every
  # later call in the turn (Anthropic task-budgets doc). Map.get: a Turn.State
  # persisted by Normandy < 2.0 has no :tokens_compacted key.
  defp task_budget_call_opts(%BaseAgentConfig{client: %{options: %{task_budget: total}}}, state)
       when is_integer(total) do
    case Map.get(state, :tokens_compacted, 0) do
      0 -> []
      compacted -> [task_budget_remaining: max(total - compacted, 0)]
    end
  end

  defp task_budget_call_opts(_config, _state), do: []

  # The call after the last tool round (the core's final: true) keeps the loop's
  # system prompt, tools and response model, and asks for no more tool calls.
  defp final_call_opts(%{final: true}), do: [tool_choice: :none]

  defp final_call_opts(_request), do: []

  defp reask_call_opts(%{reask: reask}), do: [reask: reask]
  defp reask_call_opts(_request), do: []

  defp call_turn_llm(config, state, %{response_model: response_model} = request) do
    iteration = config.max_tool_iterations - state.iterations_left + 1

    llm_metadata =
      %{model: config.model, iteration: iteration, agent_name: config.name}
      |> Map.merge(if(Map.has_key?(request, :reask), do: %{reask: true}, else: %{}))
      |> Map.merge(Metadata.ids(config))
      |> Map.merge(
        Provider.request_metadata(config,
          stream: false,
          response_model: Prompt.call_model(response_model, config),
          output_format: Prompt.output_format(response_model, config),
          tools?: BaseAgent.has_tools?(config)
        )
      )

    with_llm_call_span(config, llm_metadata, Map.get(request, :run_usage), fn ->
      tracker = request_tracker(config)

      {r, usage, response_meta} =
        get_response_with_usage(
          config,
          response_model,
          [request_tracker: tracker] ++
            task_budget_call_opts(config, state) ++
            final_call_opts(request) ++ reask_call_opts(request)
        )

      # When this agent has no tools, strip any tool_calls the LLM may have
      # returned (e.g. a misbehaving or generic mock). Old run_without_tools
      # never inspected tool_calls on the response, so the FSM must not see
      # them either — this preserves the no-tools parity contract.
      r =
        case {BaseAgent.has_tools?(config), r} do
          {false, %{tool_calls: [_ | _]}} -> Map.put(r, :tool_calls, [])
          _ -> r
        end

      tool_calls = Map.get(r, :tool_calls) || []

      meta =
        llm_metadata
        |> Map.merge(%{has_tool_calls: tool_calls != [], tool_call_count: length(tool_calls)})
        |> llm_stop_metadata(usage, response_meta, tracker)

      {r, meta}
    end)
  end

  # The stop keys a non-streaming llm_call adds from its response: the raw usage when
  # the provider reported some, the response meta Normandy reports, the request summary.
  defp llm_stop_metadata(metadata, usage, response_meta, tracker) do
    metadata
    |> Usage.put_raw(usage)
    |> Map.merge(
      response_meta
      |> Map.take([:served_by, :input_transformations, :response_id, :finish_reason])
      |> normalize_finish_reason()
    )
    |> Map.merge(Request.summary(tracker))
  end

  # The [:normandy, :llm, :request] counter for one llm_call; its request spans
  # carry the call's ids.
  defp request_tracker(config) do
    config
    |> Metadata.ids()
    |> Map.put(:agent_name, config.name)
    |> Request.new()
  end

  @doc false
  # A remote capture in non_streaming_handlers/0, so Turn.Session.Options can recognise the
  # default dispatch_tools by name (Function.info/1) without calling into this module.
  def dispatch_turn_tools(config, calls),
    do: Dispatch.dispatch_batch(config, calls, base_agent_pipeline(config), fn _ -> :ok end)

  # Called only when convert_needed? is true (the tool-loop case). The FSM passes
  # s.output_schema (== config.output_schema, seeded in run_turn and never mutated)
  # as the third arg; we use it directly rather than reaching back into config.
  # The final response goes through convert_final_output/4, as stream/3's does. The
  # output schema is never nil here (with_default_output_schema/1).
  defp convert_turn_output(config, raw, output_schema),
    do: convert_final_output(config, raw, &turn_text(&1, output_schema), output_schema)

  # The final answer's text from a tool-loop response: a ToolCallResponse's content
  # (nil when the model wrote none). A response with no text content is neither that
  # nor the output schema's own struct (convert_final_output/4 passed that through).
  defp turn_text(%{content: content}, _output_schema) when is_binary(content) or is_nil(content),
    do: content || ""

  defp turn_text(raw, output_schema) do
    raise LLMError.new(
            type: :invalid_output,
            retryable?: false,
            detail:
              "expected the final response to be a %Normandy.Agents.ToolCallResponse{} " <>
                "or #{Describe.type_of(output_schema)} (the output schema), got " <>
                Describe.type_of(raw)
          )
  end

  # The one conversion of a turn's final response into the output schema, for run/2's
  # tool loop and stream/3 (the final call after the iteration cap included). A response that
  # is already the output schema's own struct is the filled response model (what
  # Response.content holds) and passes through; validate_turn_output/2 still checks
  # it. Anything else is converted from its text (text_of) by convert_final_text/3.
  defp convert_final_output(_config, %module{} = raw, _text_of, %module{}), do: raw

  defp convert_final_output(config, raw, text_of, output_schema),
    do: convert_final_text(config, text_of.(raw), output_schema)

  # A final answer's text as the output schema (convert_final_output/4):
  #   * a :chat_message schema gets the unwrapped text as it is; validate_turn_output/2
  #     (the next step, always) replaces an empty or whitespace-only answer (the model
  #     ended its turn with no text, AX-32) with the text of this turn's last tool-call
  #     response when it has some (chat_answer/2), else raises the :invalid_output
  #     LLMError, never a blank success. Only validate substitutes, so
  #     validate_marking_answer/4 sees every substitution;
  #   * a schema with a JSON Schema (the one the system prompt showed,
  #     prompt_output_schema/2) gets the text parsed into it under the client's
  #     :on_parse_failure policy (ParseFailure.parse_text_output/3), so an empty
  #     answer or one that does not parse raises the :invalid_output LLMError;
  #   * any other struct has nothing to parse the text into: the :invalid_output
  #     LLMError, never the raw response presented as success.
  defp convert_final_text(_config, text, %{chat_message: _} = output_schema),
    do: Map.put(output_schema, :chat_message, AgentMemory.unwrap_llm_content(text))

  defp convert_final_text(config, text, %module{} = output_schema) do
    if Normandy.Schema.json_schema(output_schema) do
      parse_text_output!(config, text, output_schema)
    else
      raise LLMError.new(
              type: :invalid_output,
              retryable?: false,
              detail:
                "expected an output schema with a JSON Schema to parse the final answer " <>
                  "into, got %#{inspect(module)}{}, which has no JSON Schema and no " <>
                  ":chat_message field; define it with io_schema"
            )
    end
  end

  defp parse_text_output!(config, text, output_schema) do
    case ParseFailure.parse_text_output(%{client: config.client}, text, output_schema) do
      {:error, %LLMError{} = error} -> raise error
      parsed -> parsed
    end
  end

  # An empty or whitespace-only answer (the model ended its turn with no text, AX-32), or
  # none (a client that returns the output struct with chat_message: nil, decision 27 A3),
  # is the :invalid_output LLMError, never a blank success (decision 22). The one check,
  # made by validate_turn_output/2 after chat_answer/2 had the chance to replace a blank
  # chat answer (a converted answer included: convert_final_text/3 leaves it to validate).
  defp ensure_answer!(answer) do
    if blank_answer?(answer) do
      raise LLMError.new(
              type: :invalid_output,
              retryable?: false,
              detail:
                "expected a final answer, got an empty one: the model ended its turn with no text"
            )
    end

    :ok
  end

  defp chat_schema?(nil), do: true

  defp chat_schema?(%{chat_message: _}), do: true

  defp chat_schema?(_schema), do: false

  defp blank_answer?(answer),
    do: is_nil(answer) or (is_binary(answer) and String.trim(answer) == "")

  # A chat agent's blank final answer after a tool round that answered: a model can write
  # its answer beside a tool call ([text, tool_use]) and end the turn with no text once the
  # result is in (e2e 16 Part B). The text of this turn's last assistant response that made
  # tool calls, unwrapped as the final text is, is then the answer; anything else (a
  # non-blank answer, no such response, a blank one) is returned unchanged for
  # ensure_answer!/1. The walk is AgentMemory.last_tool_round/2 from the current turn's
  # head: only the current turn counts, and in it only what follows its latest final
  # answer (run(config, nil) continues under the same turn_id), so an earlier run's text
  # never answers this one. The final response is not in memory yet (the core appends it
  # after the output is guarded). Memory then holds the sentence twice; a request shows it
  # once (AgentMemory.request_history/1).
  # The substitution is marked on the run :stop (answer_source: :tool_round, by
  # validate_marking_answer/4) and logged at debug with the turn id only, never the text.
  defp chat_answer(config, answer) do
    with true <- blank_answer?(answer),
         text when is_binary(text) <- last_tool_round_text(config.memory) do
      log_lifecycle(:debug, "normandy agent answer taken from the tool round",
        turn_id: config.memory.current_turn_id
      )

      text
    else
      _not_substituted -> answer
    end
  end

  defp last_tool_round_text(%AgentMemory{current_turn_id: turn_id} = memory) do
    case AgentMemory.last_tool_round(Enum.reverse(AgentMemory.entry_chain(memory)), turn_id) do
      {_entry, text} -> text
      nil -> nil
    end
  end

  # An output that breaks its schema is an error (SEC-5): run/2 returns the
  # ValidationError. Neither the value nor the errors are logged: they can hold user data.
  # A chat answer is checked for blankness first (after chat_answer/2): a chat agent with
  # no tools answers the output schema itself, so its answer is validated here and never
  # converted; a tool loop's final response that is the output schema's own struct passes
  # conversion unchanged; a converted chat answer arrives as it was (convert_final_text/3).
  # A nil output schema is the default chat schema (with_default_output_schema/1): a
  # resumed Turn.Server turn validates with its stored config.
  defp validate_turn_output(config, value) do
    value =
      with true <- chat_schema?(config.output_schema),
           %{chat_message: answer} <- value do
        answer = chat_answer(config, answer)
        ensure_answer!(answer)
        %{value | chat_message: answer}
      else
        _not_chat -> value
      end

    case ValidationMiddleware.validate_output(config, value) do
      {:ok, validated} ->
        validated || value

      {:error, errors} ->
        raise Normandy.Schema.ValidationError,
          message: "Agent output validation failed",
          errors: errors
    end
  end

  # Reproduces the per-iteration debug log the old tool loop emitted (~:539).
  # Gated on has_tools? because the old run_without_tools did NOT emit this
  # line; the FSM emits :iteration even for no-tools turns, so we suppress it
  # here to preserve logging parity for the no-tools path.
  defp emit_turn_event(config, :iteration, %{iteration: iteration}) do
    if BaseAgent.has_tools?(config) do
      log_lifecycle(:debug, "normandy agent iteration",
        agent: log_agent_name(config),
        iteration: iteration,
        pending_tool_calls: pending_tool_call_count(config)
      )
    end
  end

  defp emit_turn_event(_config, _name, _meta), do: :ok

  # Compaction at the :steering boundary. Resolves the configured Compactor and
  # the model's context window (pinned `:context_window`, else the configured
  # ModelCatalog, memoised on the config), compacts the running config.memory,
  # and logs when it actually shrinks the conversation. Every run emits
  # [:normandy, :agent, :compaction] (measurements: whichever of :tokens_before,
  # :tokens_after, :tokens_removed the compactor reported; metadata: :agent_name,
  # :model, :strategy, :compacted, :mid_round, and the compactor's :error / :reason when
  # it failed or could not size a window), so a compactor that never fires is observable.
  # `info` is the core's %{iterations_left:, mid_round:}; mid_round reaches the compactor
  # in ctx, so it can leave an open tool round alone while the conversation still fits.
  # The default config selects Compactor.NoOp, so this is observably a no-op
  # unless an agent opts into a real compactor.
  @doc false
  def compact_turn_memory(%BaseAgentConfig{} = config, %Turn.State{} = state, info) do
    {mod, opts} = InitOptions.compactor_ref(config)
    {config, window} = resolve_context_window(config, mod, opts)
    mid_round = Map.fetch!(info, :mid_round)

    ctx = %{
      model: config.model,
      window: window,
      mid_round: mid_round,
      prompt_tokens: prompt_tokens(config, state, window)
    }

    {config2, meta} = mod.maybe_compact(config, ctx, opts)

    :telemetry.execute(
      [:normandy, :agent, :compaction],
      Map.take(meta, [:tokens_before, :tokens_after, :tokens_removed, :thinking_stripped]),
      %{
        agent_name: config.name,
        model: config.model,
        strategy: Map.get(meta, :strategy),
        compacted: Map.get(meta, :compacted) == true,
        mid_round: mid_round,
        error: Map.get(meta, :error),
        reason: Map.get(meta, :reason),
        token_ratio: Map.get(meta, :token_ratio)
      }
    )

    if Map.get(meta, :compacted) do
      log_lifecycle(:debug, "normandy agent compaction",
        agent: log_agent_name(config),
        iterations_left: Map.get(info, :iterations_left),
        mid_round: mid_round,
        tokens_before: Map.get(meta, :tokens_before),
        tokens_after: Map.get(meta, :tokens_after),
        strategy: Map.get(meta, :strategy)
      )
    end

    {config2, meta}
  end

  # The window the compactor sizes against. A compactor whose needs_window?/1 is false
  # needs none; a pinned :context_window wins without a lookup (offline use, non-Claude clients);
  # otherwise the catalog, memoised per model on the config. A failed lookup
  # fails the turn: the agent asked for compaction and can't size it.
  defp resolve_context_window(config, compactor, opts) do
    cond do
      not InitOptions.compactor_needs_window?(compactor, opts) -> {config, nil}
      Keyword.has_key?(opts, :context_window) -> {config, Keyword.fetch!(opts, :context_window)}
      true -> lookup_context_window(config)
    end
  end

  defp lookup_context_window(
         %BaseAgentConfig{model: model, resolved_context_window: {model, window}} = config
       ),
       do: {config, window}

  defp lookup_context_window(%BaseAgentConfig{model: model} = config) do
    {catalog_mod, catalog_opts} = InitOptions.catalog_ref(config)

    case catalog_mod.context_window(model, with_catalog_client(config, catalog_opts)) do
      # Map.put: a BaseAgentConfig built under 1.x has no :resolved_context_window key.
      {:ok, window} when is_integer(window) and window > 0 ->
        {Map.put(config, :resolved_context_window, {model, window}), window}

      # A custom catalog's bad value must not be memoised or reach the compactor.
      {:ok, other} ->
        raise Normandy.ModelCatalogError,
          model: model,
          reason: {:invalid_context_window, other}

      {:error, reason} ->
        raise Normandy.ModelCatalogError, model: model, reason: reason
    end
  end

  defp with_catalog_client(
         %BaseAgentConfig{client: %Normandy.LLM.ClaudioAdapter{} = client},
         opts
       ),
       do:
         Keyword.put_new_lazy(opts, :client, fn ->
           ClaudioAdapter.to_claudio_client(client)
         end)

  defp with_catalog_client(_config, opts), do: opts

  # ── End Turn FSM production interpreter ──────────────────────────────────────

  # Streaming analog of run_turn/2: the same admission, then the FSM driven with the
  # streaming handler set. Returns {config, output}, the output converted to the output
  # schema (streaming_handlers/2). A failed stream raises its Normandy.LLMError from
  # inside the llm_call span (stream_llm_attempt/5); stream/3 returns it.
  defp run_stream_turn(config, user_input, callback, run_usage) when is_function(callback, 1) do
    {config, state} = config |> admit_turn_input(user_input) |> new_stream_turn()

    handlers =
      callback |> streaming_handlers() |> with_run_usage(run_usage) |> HookHandlers.wrap(config)

    {config, final_state} = Driver.drive(state, handlers, config)
    {{config, final_state.final_response}, final_state}
  end

  # ── Streaming Turn FSM handlers (Phase 1d) ───────────────────────────────────

  @doc false
  # The final call after max_tool_iterations streams like any other; the core converts
  # its message (Turn.convert_needed?/1).
  def streaming_handlers(callback) do
    %Driver.Handlers{
      call_llm: fn config, state, request -> call_stream_llm(config, state, callback, request) end,
      dispatch_tools: fn config, calls -> dispatch_stream_tools(config, calls, callback) end,
      convert: fn config, message, output_schema ->
        stream_output(config, message, output_schema, callback)
      end,
      validate: &validate_turn_output/2,
      guard: fn _config, _value -> :ok end,
      append: fn config, role, content -> append_stream_message(config, role, content) end,
      compact: &compact_turn_memory/3,
      emit: &emit_turn_event/3
    }
  end

  # Accumulate-mode output guardrails run on the streamed text before it is converted;
  # they report, they don't block (the text already reached the caller).
  defp stream_output(config, message, output_schema, callback) do
    run_streaming_output_guardrails(config, message, callback)
    convert_stream_output(config, message, output_schema)
  end

  # The streamed message as the output schema: it goes through
  # convert_final_output/4, the conversion run/2's tool loop uses (the system prompt
  # carried a non-chat schema, see build_stream_request/1). The output schema is never
  # nil here (with_default_output_schema/1).
  defp convert_stream_output(config, message, %{__struct__: _} = schema),
    do: convert_final_output(config, message, &extract_streaming_text/1, schema)

  # Streams one LLM call to a final message, augmenting it with a :tool_calls key
  # so the pure FSM (which branches on .tool_calls) can dispatch. Tool calls are
  # stripped for no-tools agents (parity: a no-tools stream never executes tools),
  # mirroring call_turn_llm's no-tools strip. A stream failure raises its LLMError
  # from inside the llm_call span, so the span emits :exception with `kind: :error`
  # and the LLMError, as run/2's call does; stream/3 rescues and returns it.
  defp call_stream_llm(config, state, callback, turn_request) do
    iteration = config.max_tool_iterations - state.iterations_left + 1

    llm_metadata =
      %{model: config.model, iteration: iteration, agent_name: config.name}
      |> Map.merge(Metadata.ids(config))
      |> Map.merge(
        Provider.request_metadata(config,
          stream: true,
          response_model: nil,
          output_format: Prompt.output_format(%ToolCallResponse{}, config),
          tools?: BaseAgent.has_tools?(config)
        )
      )

    final_message =
      with_llm_call_span(config, llm_metadata, Map.get(turn_request, :run_usage), fn ->
        stream_llm_attempt(config, state, callback, llm_metadata, turn_request)
      end)

    tool_calls =
      if BaseAgent.has_tools?(config), do: extract_tool_calls(final_message) || [], else: []

    Map.put(final_message, :tool_calls, tool_calls)
  end

  # Runs inside the llm_call span: a failed stream raises here so the span emits
  # :exception rather than :stop.
  defp stream_llm_attempt(config, state, callback, llm_metadata, turn_request) do
    {request, prefix_key, estimate} = build_stream_request(config)

    request = %{
      request
      | task_budget_remaining:
          Keyword.get(task_budget_call_opts(config, state), :task_budget_remaining),
        tool_choice: Keyword.get(final_call_opts(turn_request), :tool_choice)
    }

    {callback, first_chunk} = track_first_chunk(callback)
    tracker = request_tracker(config)

    case stream_from_llm(config, request, callback, first_chunk, tracker) do
      {:ok, final_message} ->
        # The streamed stop reason is the provider's string; as an atom it reads like
        # the sync path's. Cut off or refused raises here, inside the llm_call span, before
        # the core sees the message: no tool runs and nothing is appended. Deltas already
        # delivered to the callback stay delivered.
        final_message = Map.update(final_message, :stop_reason, nil, &Call.stop_reason/1)

        case Call.check_stop_reason(final_message) do
          {:ok, _} -> :ok
          {:error, error} -> raise error
        end

        # The prefix this response was produced under and the estimate of its request
        # (AX-12), stamped when it is appended.
        final_message =
          final_message
          |> Map.put(:prefix_key, prefix_key)
          |> Map.put(:estimated_input_tokens, estimate)

        tcs =
          if BaseAgent.has_tools?(config), do: extract_tool_calls(final_message) || [], else: []

        {final_message,
         llm_metadata
         |> Map.merge(%{has_tool_calls: tcs != [], tool_call_count: length(tcs)})
         |> Map.merge(stream_meta(final_message))
         |> Map.merge(first_chunk_meta(first_chunk))
         |> Map.merge(Request.summary(tracker))
         |> Usage.put_raw(Map.get(final_message, :usage))}

      {:error, error} ->
        # Only the error: the span's telemetry carries the raised term, and the
        # config holds the client.
        raise LLMError.wrap(error)
    end
  end

  # The streamed counterpart of the adapter's response_meta/1. Streaming calls
  # cannot use :fallbacks, so message_start's model is the one that served.
  defp stream_meta(final_message) do
    served_by =
      case Map.get(final_message, :model) do
        model when is_binary(model) -> %{served_by: model}
        _ -> %{}
      end

    served_by =
      served_by
      |> put_present(:response_id, Map.get(final_message, :id))
      |> put_present(:finish_reason, finish_reason(Map.get(final_message, :stop_reason)))

    case Map.get(final_message, :input_transformations) do
      [_ | _] = transformations -> Map.put(served_by, :input_transformations, transformations)
      _ -> served_by
    end
  end

  # One type for consumers: the provider's stop reason as a string.
  defp finish_reason(nil), do: nil

  defp finish_reason(reason) when is_atom(reason), do: Atom.to_string(reason)

  defp finish_reason(reason), do: reason

  defp normalize_finish_reason(%{finish_reason: reason} = meta),
    do: Map.put(meta, :finish_reason, finish_reason(reason))

  defp normalize_finish_reason(meta), do: meta

  defp put_present(map, _key, nil), do: map

  defp put_present(map, key, value), do: Map.put(map, key, value)

  # Wraps the stream callback to note when the first content chunk (a text delta,
  # a thinking delta or a tool-use start; not message_start/stop) arrives.
  # Returns the wrapped callback and a tracker: an atomics array whose slot 1 holds
  # the elapsed native time + 1 (0 = not seen) and slot 2 the start of the current
  # attempt, which mark_attempt_start/1 resets so retry backoff is not counted.
  defp track_first_chunk(callback) when is_function(callback, 1) do
    tracker = :atomics.new(2, [])
    mark_attempt_start(tracker)

    wrapped = fn %StreamEvent{type: type} = event ->
      if type in [:text_delta, :thinking_delta, :tool_use_start] and
           :atomics.get(tracker, 1) == 0 do
        :atomics.put(tracker, 1, System.monotonic_time() - :atomics.get(tracker, 2) + 1)
      end

      callback.(event)
    end

    {wrapped, tracker}
  end

  defp mark_attempt_start(tracker), do: :atomics.put(tracker, 2, System.monotonic_time())

  defp first_chunk_meta(tracker) do
    case :atomics.get(tracker, 1) do
      0 -> %{}
      elapsed -> %{time_to_first_chunk: elapsed - 1}
    end
  end

  # dispatch_turn_tools/2 with the streaming per-tool :tool_result callback.
  defp dispatch_stream_tools(config, calls, callback) do
    Dispatch.dispatch_batch(config, calls, base_agent_pipeline(config), fn result ->
      callback.(%StreamEvent{type: :tool_result, data: result})
    end)
  end

  # Assistant turns are persisted as a %ToolCallResponse{} built from content
  # blocks so tool_use survives AgentMemory.history/1 re-serialization; the
  # synthetic :tool_calls key added in call_stream_llm/3 for FSM branching is
  # dropped (the fresh struct doesn't carry it through persistence). The final
  # answer, already converted to the output schema, and other roles (e.g. "tool")
  # persist unchanged.
  defp append_stream_message(config, "assistant", content) do
    tool_calls = extract_tool_calls(content) || []
    message = build_streaming_assistant_response(content, tool_calls)
    Map.put(config, :memory, AgentMemory.add_message(config.memory, "assistant", message))
  end

  defp append_stream_message(config, role, content) do
    Map.put(config, :memory, AgentMemory.add_message(config.memory, role, content))
  end

  # ── End streaming Turn FSM handlers ──────────────────────────────────────────

  # Extract tool calls from streaming response
  defp extract_tool_calls(%{content: content}) when is_list(content) do
    content
    |> Enum.filter(&(&1["type"] == "tool_use"))
    |> case do
      [] -> nil
      tool_calls -> tool_calls
    end
  end

  defp extract_tool_calls(_response), do: nil

  # Build a ToolCallResponse from a streamed final_response so the assistant
  # turn survives AgentMemory.history/1 re-serialization. Without this, the
  # generic Map BaseIOSchema impl stringifies the whole response map and the
  # next LLM call loses its tool_use content blocks.
  defp build_streaming_assistant_response(%{content: content} = response, tool_calls)
       when is_list(content) do
    text =
      content
      |> Enum.filter(&(&1["type"] == "text"))
      |> Enum.map_join("", &Map.get(&1, "text", ""))

    calls =
      Enum.map(tool_calls || [], fn block ->
        %ToolCall{
          id: block["id"],
          name: block["name"],
          input: Dispatch.normalize_tool_input(block["input"])
        }
      end)

    %ToolCallResponse{
      content: if(text == "", do: nil, else: text),
      tool_calls: calls,
      thinking: ToolCallResponse.thinking_blocks(content),
      prefix_key: Map.get(response, :prefix_key),
      content_blocks: ToolCallResponse.api_blocks(content),
      stop_reason: stream_stop_reason(Map.get(response, :stop_reason)),
      input_tokens: Map.get(response, :input_tokens),
      estimated_input_tokens: Map.get(response, :estimated_input_tokens)
    }
  end

  defp build_streaming_assistant_response(other, _), do: other

  defp stream_stop_reason(nil), do: nil

  defp stream_stop_reason(reason), do: Response.stop_reason(reason)

  # The part of the next request that is not history (AX-12): its system prompt and tool
  # definitions, estimated like the history. Nothing to size against without a window.
  defp prompt_tokens(_config, _state, nil), do: 0

  defp prompt_tokens(config, %Turn.State{response_model: response_model}, _window),
    do: Prompt.estimate(config, Prompt.call_model(response_model, config))

  # The request for a streaming LLM call, with thinking left out where the system
  # prompt or tools changed since it was produced (see get_response_with_usage/3),
  # the prefix key this request runs under and its estimate (AX-12).
  # A non-chat output schema goes in the system prompt, as on the tool-loop path
  # (prompt_output_schema/2): the streamed text is parsed into it. A chat schema
  # streams plain text, so it shows none.
  defp build_stream_request(config) do
    prompt = Prompt.parts(config, %ToolCallResponse{})
    tool_schemas = Prompt.tool_schemas(config)

    # Streaming calls cannot use :fallbacks, so the requested model produces it.
    prefix_key =
      ToolCallResponse.prefix_key(LLMRequest.system_prompt(prompt), tool_schemas, config.model)

    request = %Normandy.LLM.Request{
      model: config.model,
      system: prompt.system,
      output_schema_prompt: prompt.output_schema_prompt,
      context_prompt: prompt.context_prompt,
      messages: AgentMemory.request_messages_for(config.memory, prefix_key),
      output_format: Prompt.output_format(%ToolCallResponse{}, config),
      temperature: config.temperature,
      max_tokens: config.max_tokens,
      tools: tool_schemas,
      mcp_servers: config.mcp_servers
    }

    {request, prefix_key, Prompt.estimate_request(prompt, tool_schemas, config.memory)}
  end

  # Retry and the circuit breaker cover a stream like a non-streaming call, but
  # a stream is retried only until its first event reaches the callback: after
  # that the caller has seen output, and a retry would show it twice.
  # Each attempt is one [:normandy, :llm, :request] span, emitted here because the
  # stream is consumed here (adapters emit none for stream/3).
  defp stream_from_llm(config, request, callback, first_chunk, tracker) do
    delivered = :atomics.new(1, [])
    callback = track_delivery(callback, delivered)

    request_metadata = %{
      model: config.model,
      provider: Provider.provider(config.client),
      stream: true
    }

    attempt = fn ->
      mark_attempt_start(first_chunk)
      Request.note_call(tracker)

      Request.span(
        tracker,
        nil,
        request_metadata,
        fn -> config |> stream_attempt(request, callback) |> with_stream_request_size() end,
        &stream_request_outcome/1
      )
    end

    case with_resilience(config, attempt, fn -> :atomics.get(delivered, 1) == 0 end) do
      {:ok, _final} = ok ->
        ok

      {:error, %LLMError{} = error} ->
        {:error, error}

      {:error, {reason, attempts, errors}} when is_integer(attempts) and is_list(errors) ->
        stream_error(reason)

      {:error, reason} ->
        stream_error(reason)
    end
  end

  # with_request_size/1 for a streamed attempt: its final message's own usage.
  defp with_stream_request_size({:ok, %{} = final_message}),
    do:
      {:ok,
       Map.put(
         final_message,
         :input_tokens,
         Usage.request_input_tokens(Map.get(final_message, :usage))
       )}

  defp with_stream_request_size(result), do: result

  defp stream_request_outcome({:ok, final_message}) do
    {:ok,
     Request.stop_metadata(
       Map.get(final_message, :id),
       Map.get(final_message, :stop_reason),
       Map.get(final_message, :usage)
     )}
  end

  defp stream_request_outcome({:error, %LLMError{} = error}), do: {:error, error}

  defp track_delivery(callback, delivered) when is_function(callback, 1) do
    fn event ->
      :atomics.put(delivered, 1, 1)
      callback.(event)
    end
  end

  defp stream_error(%LLMError{} = error), do: {:error, error}

  defp stream_error(reason), do: raise_llm_call_error(reason)

  # One stream from the LLM. A client that can't stream answers
  # {:error, %LLMError{type: :unsupported}} (Normandy.LLM.Call).
  defp stream_attempt(config, request, callback) do
    case Call.stream(config.client, request, []) do
      {:ok, stream} ->
        # Normandy, not the adapter, delivers events to the caller's callback, in
        # stream order, as the stream is consumed.
        stream = Stream.each(stream, &deliver_stream_event(&1, callback))

        if incremental_output_guards?(config),
          do: consume_stream_with_incremental_guards(stream, config, callback),
          else: consume_stream(stream)

      {:error, %LLMError{}} = error ->
        error
    end
  end

  # Consumes a stream with no incremental output guards: the whole stream, then the
  # final message, or the stream's error with the usage of the events it delivered.
  defp consume_stream(stream) do
    events = Enum.to_list(stream)

    case StreamProcessor.stream_error(events) do
      nil -> {:ok, StreamProcessor.build_final_message(events)}
      %LLMError{} = error -> {:error, stream_error_with_usage(error, events)}
    end
  end

  # The events the stream callback receives, from the adapter-neutral stream events
  # (Normandy.Agents.Model, "Stream events"). Everything else is not delivered.
  defp deliver_stream_event(%{type: "message_start", message: message}, callback),
    do:
      callback.(%StreamEvent{
        type: :message_start,
        data: %{id: message["id"], model: message["model"]}
      })

  defp deliver_stream_event(
         %{type: "content_block_delta", delta: %{"type" => "text_delta", "text" => text}},
         callback
       ),
       do: callback.(%StreamEvent{type: :text_delta, data: text})

  defp deliver_stream_event(
         %{type: "content_block_delta", delta: %{"type" => "thinking_delta", "thinking" => text}},
         callback
       ),
       do: callback.(%StreamEvent{type: :thinking_delta, data: text})

  defp deliver_stream_event(
         %{type: "content_block_start", content_block: %{"type" => "tool_use"} = tool},
         callback
       ),
       do:
         callback.(%StreamEvent{
           type: :tool_use_start,
           data: %{id: tool["id"], name: tool["name"]}
         })

  defp deliver_stream_event(%{type: "message_stop"}, callback),
    do: callback.(%StreamEvent{type: :message_stop, data: nil})

  defp deliver_stream_event(_event, _callback), do: :ok

  # Consumes a stream event-by-event, running output guards every
  # `guardrails[:chunk_size]` bytes of accumulated text. On violation,
  # halts consumption, emits telemetry + the :guardrail_violation callback
  # event, strips any partial tool-use block from the response, and returns
  # `{:ok, final_message}`. A stream that failed (error event,
  # {:error, _} item, no message_stop) without a guardrail halt returns
  # `{:error, %LLMError{}}`; a guardrail halt is a deliberate stop, not a failure.
  defp consume_stream_with_incremental_guards(stream, config, callback) do
    guards = BaseAgentConfig.guardrail(config, :output)
    chunk_size = BaseAgentConfig.guardrail(config, :chunk_size)
    report = &report_incremental_violation(config, guards, &1, callback)

    initial = %{events: [], accumulated: "", since_last_check: 0, violations: [], halted?: false}

    final_acc =
      stream
      |> Enum.reduce_while(initial, &guard_chunk_step(&1, &2, {guards, chunk_size}, report))
      |> tail_check(guards, report)

    events = Enum.reverse(final_acc.events)

    # A guardrail halt is a deliberate stop (no message_stop); anything else
    # that failed is an error even if the tail check also found a violation.
    stream_error = if final_acc.halted?, do: nil, else: StreamProcessor.stream_error(events)

    case stream_error do
      %LLMError{} = error ->
        {:error, stream_error_with_usage(error, events)}

      nil ->
        build_incremental_final_message(events, final_acc)
    end
  end

  # One stream event: accumulate it, and run the output guards over the text so far
  # once `chunk_size` bytes of text arrived since the last check. A violation halts.
  defp guard_chunk_step(event, acc, {guards, chunk_size}, report) do
    text_delta = extract_text_delta_for_guard(event)
    since = acc.since_last_check + byte_size(text_delta)

    acc = %{
      acc
      | events: [event | acc.events],
        accumulated: acc.accumulated <> text_delta,
        since_last_check: since
    }

    if text_delta != "" and since >= chunk_size,
      do: check_chunk(acc, guards, report),
      else: {:cont, acc}
  end

  defp check_chunk(acc, guards, report) do
    case Normandy.Guardrails.run(guards, acc.accumulated) do
      {:ok, _} ->
        {:cont, %{acc | since_last_check: 0}}

      {:error, violations} ->
        report.(violations)
        {:halt, %{acc | violations: violations, halted?: true}}
    end
  end

  # Tail check: when the stream ends without crossing `chunk_size` since the
  # last successful check, the tail bytes were never inspected. Run one
  # final pass so short outputs (total length < chunk_size) can't bypass
  # guards.
  defp tail_check(%{violations: [], since_last_check: since} = acc, guards, report)
       when since > 0 do
    case Normandy.Guardrails.run(guards, acc.accumulated) do
      {:ok, _} ->
        acc

      {:error, violations} ->
        report.(violations)
        %{acc | violations: violations}
    end
  end

  defp tail_check(acc, _guards, _report), do: acc

  # The events received before a stream failed still bill: attach their usage
  # (message_start input/cache counts, message_delta output) to the error.
  defp stream_error_with_usage(%LLMError{} = error, events) do
    usage =
      events
      |> Enum.filter(&match?(%{type: type} when type in ["message_start", "message_delta"], &1))
      |> StreamProcessor.build_final_message()
      |> Map.get(:usage)

    LLMError.with_usage(error, if(usage == %{}, do: nil, else: usage))
  end

  defp build_incremental_final_message(events, final_acc) do
    final_message = StreamProcessor.build_final_message(events)

    case final_acc.violations do
      [] -> {:ok, final_message}
      _violations -> {:ok, strip_partial_tool_use(final_message)}
    end
  end

  defp report_incremental_violation(config, guards, violations, callback) do
    emit_guardrail_violation(:output, config, guards, violations, %{
      streaming: true,
      mode: :incremental
    })

    callback.(%StreamEvent{
      type: :guardrail_violation,
      data: %{stage: :output, mode: :incremental, violations: violations}
    })

    :ok
  end

  defp extract_text_delta_for_guard(%{
         type: "content_block_delta",
         delta: %{"type" => "text_delta", "text" => text}
       })
       when is_binary(text),
       do: text

  defp extract_text_delta_for_guard(_), do: ""

  # Drops non-text content blocks from the final_message. Used on incremental
  # cancel so a halted stream doesn't commit an in-flight tool-use block —
  # if we halt output, we also shouldn't execute the tool the LLM was
  # assembling.
  defp strip_partial_tool_use(%{content: content} = message) when is_list(content) do
    text_only =
      Enum.filter(content, fn
        %{"type" => "text"} -> true
        _ -> false
      end)

    %{message | content: text_only}
  end

  defp strip_partial_tool_use(message), do: message

  # Admission initialises the turn inside the run span, so the id is only known at
  # stop; the run result carries the config whose memory holds it.
  defp put_turn_id(stop_metadata, {%BaseAgentConfig{} = config, _response}) do
    case Metadata.turn_id(config) do
      nil -> stop_metadata
      turn_id -> Map.put_new(stop_metadata, :turn_id, turn_id)
    end
  end

  defp put_turn_id(stop_metadata, _result), do: stop_metadata

  # on_turn_end runs after the run span closes, on both outcomes, so its time is not
  # the run's and its hook span is not the run's child; a raised run's exception is
  # re-raised unchanged after the hook (the Runner never raises for on_turn_end).
  defp with_agent_run_span(config, telemetry_metadata, fun) do
    Span.span([:normandy, :agent, :run], telemetry_metadata, fn ->
      log_lifecycle(:debug, "normandy agent run start",
        agent: log_agent_name(config),
        iteration: 0,
        max_iterations: max_run_iterations(config)
      )

      started_at = System.monotonic_time()

      # A failure is not logged here. A Normandy error reaches the caller (run/3 returns
      # it, run!/3 raises it) and the run :exception telemetry; a bug is raised to the
      # caller, and the boundary that turns it into a value (AgentProcess, Reactive, a
      # workflow step, Turn.Server, the A2A server) logs it once.
      {result, stop_metadata} = fun.()
      stop_metadata = put_turn_id(stop_metadata, result)
      duration_ms = Map.get(stop_metadata, :duration_ms, elapsed_ms(started_at))

      log_lifecycle(:debug, "normandy agent run stop",
        agent: log_agent_name(config),
        iterations: Map.get(stop_metadata, :iterations, 0),
        status: :ok,
        duration_ms: duration_ms
      )

      {result, stop_metadata}
    end)
  catch
    kind, reason ->
      stacktrace = __STACKTRACE__
      BaseAgentGlue.turn_end_raised(config, kind, reason, stacktrace)
      :erlang.raise(kind, reason, stacktrace)
  else
    result ->
      BaseAgentGlue.turn_end_ok(config, result)
      result
  end

  # `run_usage` is the run's Normandy.Telemetry.RunUsage (nil outside a run, as for
  # get_response/2): a call that reaches :stop adds its counts to it.
  defp with_llm_call_span(config, telemetry_metadata, run_usage, fun) do
    Span.span([:normandy, :agent, :llm_call], telemetry_metadata, fn ->
      log_lifecycle(:debug, "normandy llm call start",
        agent: log_agent_name(config),
        model: config.model,
        iteration: Map.get(telemetry_metadata, :iteration)
      )

      started_at = System.monotonic_time()

      {result, stop_metadata} = fun.()
      duration_ms = elapsed_ms(started_at)
      stop_metadata = merge_normalized_usage(stop_metadata, result)
      :ok = RunUsage.add(run_usage, stop_metadata)
      input_tokens = Map.get(stop_metadata, :input_tokens)
      output_tokens = Map.get(stop_metadata, :output_tokens)

      log_metadata = [
        agent: log_agent_name(config),
        model: config.model,
        iteration: Map.get(telemetry_metadata, :iteration),
        duration_ms: duration_ms,
        input_tokens: input_tokens,
        output_tokens: output_tokens,
        has_tool_calls: Map.get(stop_metadata, :has_tool_calls, false)
      ]

      log_metadata =
        case Map.fetch(stop_metadata, :served_by) do
          {:ok, served_by} -> log_metadata ++ [served_by: served_by]
          :error -> log_metadata
        end

      log_lifecycle(:debug, "normandy llm call stop", log_metadata)
      log_dropped_thinking(Map.get(stop_metadata, :input_transformations, []), log_metadata)

      {result, stop_metadata}
    end)
  end

  defp with_tool_execute_span(config, tool_name, telemetry_metadata, fun) do
    Span.span([:normandy, :tool, :execute], telemetry_metadata, fn ->
      log_lifecycle(:debug, "normandy tool execute start",
        agent: log_agent_name(config),
        tool: tool_name
      )

      started_at = System.monotonic_time()

      {result, stop_metadata} = fun.()

      log_lifecycle(:debug, "normandy tool execute stop",
        agent: log_agent_name(config),
        tool: tool_name,
        duration_ms: elapsed_ms(started_at),
        status: Map.get(stop_metadata, :status, :ok)
      )

      {result, stop_metadata}
    end)
  end

  # The chokepoint pipeline BaseAgent uses: the agent's selected behaviours
  # (default bundle = allow-all policy, no-op budget, no hooks) adapted into a
  # %Dispatch.Pipeline{}, plus a telemetry-instrumented execute_fn so tool spans
  # keep nesting under the agent.run span. With the default (nil) bundle this is
  # byte-identical to the pre-Phase-2 default_pipeline/0 + span_execute path.
  @doc false
  def base_agent_pipeline(config) do
    %{
      Config.to_pipeline(config.behaviours)
      | execute_fn: &span_execute/4
    }
  end

  # The stop metadata adds :status and, for a failed execution, :error_type (why
  # it failed, see Executor.error_type/0). The model sees the same {:error, msg}.
  defp span_execute(config, %Dispatch.Invocation{} = invocation, tool_name, %ToolCall{} = call) do
    tool_meta = Metadata.tool(config, call, invocation.tool)

    with_tool_execute_span(config, tool_name, tool_meta, fn ->
      {r, error_type} =
        Executor.execute_tool_classified(
          invocation.tool,
          Dispatch.executor_opts(config, invocation, call)
        )

      stop_meta =
        case error_type do
          nil -> Map.put(tool_meta, :status, elem(r, 0))
          type -> Map.merge(tool_meta, %{status: elem(r, 0), error_type: type})
        end

      {r, stop_meta}
    end)
  end

  # The API dropped a replayed thinking block because its history changed since it
  # was produced (client.options :thinking_block_binding is :drop_block). The turn
  # goes on without that reasoning; a steady stream of these means something
  # rewrites the conversation (often a context provider changing the system prompt).
  defp log_dropped_thinking(transformations, log_metadata) do
    for %{"type" => "thinking_dropped"} = t <- transformations do
      log_lifecycle(
        :warning,
        "normandy thinking block dropped by the API at #{t["path"]} (#{t["reason"]})",
        Keyword.take(log_metadata, [:agent, :model])
      )
    end

    :ok
  end

  defp log_lifecycle(level, message, metadata) do
    Logger.log(level, message, metadata)
  end

  defp elapsed_ms(started_at) do
    (System.monotonic_time() - started_at)
    |> System.convert_time_unit(:native, :millisecond)
  end

  # Normalized token counts (Normandy.Telemetry.Usage) beside the raw `usage`,
  # from the stop metadata's usage or, failing that, the result itself (a usage
  # map or a response carrying one). Absent counts stay absent.
  defp merge_normalized_usage(stop_metadata, result) do
    usage =
      case Map.get(stop_metadata, :usage) do
        nil -> usage_of(result)
        usage -> usage
      end

    Map.merge(stop_metadata, Usage.normalize(usage))
  end

  defp usage_of(%{} = result) do
    if Usage.normalize(result) == %{},
      do: Map.get(result, :usage) || Map.get(result, "usage"),
      else: result
  end

  @spec raise_llm_call_error(term()) :: no_return()
  defp raise_llm_call_error(%LLMError{} = error), do: raise(error)

  defp raise_llm_call_error(:open),
    do:
      raise(
        LLMError.new(type: :circuit_open, retryable?: false, detail: "circuit breaker is open")
      )

  defp raise_llm_call_error({:exception, error, stacktrace}) do
    if Kernel.is_exception(error) do
      reraise(error, stacktrace)
    else
      raise LLMError.wrap({:exception, error})
    end
  end

  # CircuitBreaker's rescue carries no stacktrace; the exception keeps its type.
  defp raise_llm_call_error({:exception, error}) do
    if Kernel.is_exception(error) do
      raise error
    else
      raise LLMError.wrap({:exception, error})
    end
  end

  defp raise_llm_call_error(reason), do: raise(LLMError.wrap(reason))

  defp pending_tool_call_count(%BaseAgentConfig{memory: memory}) do
    case AgentMemory.latest_message(memory) do
      %Message{role: "assistant", content: content} ->
        content |> Map.get(:tool_calls, []) |> length()

      _ ->
        0
    end
  end

  defp max_run_iterations(config) do
    if BaseAgent.has_tools?(config) do
      config.max_tool_iterations
    else
      1
    end
  end

  defp log_agent_name(%BaseAgentConfig{name: name}) when is_binary(name) do
    case String.trim(name) do
      "" -> "unnamed_agent"
      trimmed -> trimmed
    end
  end

  defp log_agent_name(%BaseAgentConfig{name: nil}), do: "unnamed_agent"

  defp log_agent_name(%BaseAgentConfig{name: name}) when is_atom(name), do: Atom.to_string(name)

  defp log_agent_name(%BaseAgentConfig{}), do: "unnamed_agent"

  # Runs input guardrails and raises Normandy.Guardrails.ViolationError on any
  # violation. Mirrors the input-side raise behaviour of ValidationMiddleware —
  # a rejected input is a hard halt, not a soft pass-through. Delegates to
  # admit/2 so the bang and non-bang entries share guard execution + telemetry;
  # the only difference is that a block here raises rather than returns.
  defp run_input_guardrails!(%BaseAgentConfig{} = config, value) do
    case BaseAgent.admit(config, value) do
      :ok ->
        :ok

      {:block, violations} ->
        raise Normandy.Guardrails.ViolationError,
          message: "Agent input guardrail violation",
          violations: violations
    end
  end

  # Runs output guardrails before the answer is appended to memory. A violation
  # raises (guardrails[:on_violation] == :block, the default), so the answer
  # is neither returned nor saved; with :warn it is logged and the turn goes on.
  # Telemetry is emitted either way.
  defp run_output_guardrails(%BaseAgentConfig{} = config, value) do
    case BaseAgentConfig.guardrail(config, :output) do
      [] -> :ok
      guards -> check_output(config, guards, value)
    end
  end

  defp check_output(config, guards, value) do
    case Normandy.Guardrails.run(guards, value) do
      {:ok, _value} ->
        :ok

      {:error, violations} ->
        emit_guardrail_violation(:output, config, guards, violations)
        output_violation(BaseAgentConfig.guardrail(config, :on_violation), violations)
    end
  end

  defp output_violation(:block, violations) do
    raise Normandy.Guardrails.ViolationError,
      message: "Agent output guardrail violation",
      violations: violations
  end

  # The log names the guards, the paths and the count, never the messages: a message
  # quotes the guard's configuration (ForbiddenSubstrings' term, RegexGuard's pattern),
  # which can be the very secret the guard keeps out of the answer. Only the caller's
  # reply carries the messages (the ViolationError under :block).
  defp output_violation(:warn, violations) do
    Logger.warning("Agent output guardrail violation: " <> violation_summary(violations))
    :ok
  end

  # "ForbiddenSubstrings at chat_message (1 violation)"
  defp violation_summary(violations) do
    guards =
      violations
      |> Enum.map(&(&1 |> Map.get(:guard) |> guard_name()))
      |> Enum.uniq()
      |> Enum.join(", ")

    paths =
      violations
      |> Enum.map(&(&1 |> Map.get(:path, []) |> path_name()))
      |> Enum.uniq()
      |> Enum.join(", ")

    count = length(violations)
    "#{guards} at #{paths} (#{count} #{if count == 1, do: "violation", else: "violations"})"
  end

  defp guard_name(module) when is_atom(module) and not is_nil(module),
    do: module |> inspect() |> String.split(".") |> List.last()

  defp guard_name(_unknown), do: "a guard"

  defp path_name([]), do: "the value"

  defp path_name(path) when is_list(path), do: Enum.map_join(path, ".", &path_segment/1)

  defp path_name(_other), do: "the value"

  defp path_segment(segment) when is_atom(segment) or is_integer(segment), do: to_string(segment)

  defp path_segment(segment), do: Describe.type_of(segment)

  defp emit_guardrail_violation(stage, config, guards, violations, extra_meta \\ %{}) do
    :telemetry.execute(
      [:normandy, :agent, :guardrail, :violation],
      %{count: length(violations)},
      Map.merge(
        %{
          stage: stage,
          agent_name: config.name,
          guards: Enum.map(guards, &guard_module/1),
          violations: ViolationError.reduce_violations(violations)
        },
        extra_meta
      )
    )
  end

  # Emits the admission-decision event. Separate from :violation so consumers
  # can monitor admit/block/error rates on a single stream regardless of
  # outcome. Only emitted from admit/2,3 (and the in-turn path that delegates to
  # it), and only when guardrails are configured.
  defp emit_guardrail_decision(outcome, config, guards, violations) do
    :telemetry.execute(
      [:normandy, :agent, :guardrail, :decision],
      %{count: length(violations)},
      %{
        stage: :input,
        outcome: outcome,
        agent_name: config.name,
        guards: Enum.map(guards, &guard_module/1),
        violations: ViolationError.reduce_violations(violations)
      }
    )
  end

  # A block whose violation came from a crashed guard (on_error: :closed) is an
  # :error outcome; an ordinary policy rejection is a :block. run/3 short-circuits
  # on the first failing guard, so violations originate from a single guard.
  defp decision_outcome(violations) do
    if Enum.any?(violations, &(Map.get(&1, :constraint) == :guard_error)) do
      :error
    else
      :block
    end
  end

  defp guard_module(mod) when is_atom(mod), do: mod

  defp guard_module({mod, _opts}), do: mod

  # Runs output guardrails on the accumulated text of a streaming final message.
  # Dispatches by mode: :accumulate runs guards after the stream completes
  # (logged and reported, not blocked: the text already reached the caller); :incremental is a
  # no-op here because guards already ran at chunk boundaries inside
  # `consume_stream_with_incremental_guards/3`. Returns :ok.
  defp run_streaming_output_guardrails(%BaseAgentConfig{} = config, message, callback) do
    guards = BaseAgentConfig.guardrail(config, :output)

    if guards == [] or BaseAgentConfig.guardrail(config, :streaming_mode) == :incremental,
      do: :ok,
      else: check_streamed_text(config, guards, message, callback)
  end

  defp check_streamed_text(config, guards, message, callback) do
    case Normandy.Guardrails.run(guards, extract_streaming_text(message)) do
      {:ok, _} ->
        :ok

      {:error, violations} ->
        emit_guardrail_violation(:output, config, guards, violations, %{
          streaming: true,
          mode: :accumulate
        })

        # No violation text: it quotes the output.
        log_lifecycle(:warning, "normandy agent streaming output guardrail violation",
          agent: log_agent_name(config),
          guards: Enum.map(guards, &guard_module/1)
        )

        callback.(%StreamEvent{
          type: :guardrail_violation,
          data: %{stage: :output, mode: :accumulate, violations: violations}
        })

        :ok
    end
  end

  # Concatenates text from a streaming final_response's content blocks into a
  # single string. Tool-use blocks and other non-text content are skipped —
  # guardrails on structured content are a non-streaming concern.
  defp extract_streaming_text(%{content: content}) when is_list(content) do
    content
    |> Enum.map_join("", fn
      %{"type" => "text", "text" => text} when is_binary(text) -> text
      _ -> ""
    end)
  end

  defp extract_streaming_text(_), do: ""

  defp incremental_output_guards?(config) do
    BaseAgentConfig.guardrail(config, :output) != [] and
      BaseAgentConfig.guardrail(config, :streaming_mode) == :incremental
  end
end
