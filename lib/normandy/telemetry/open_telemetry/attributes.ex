defmodule Normandy.Telemetry.OpenTelemetry.Attributes do
  @moduledoc false
  # What a Normandy telemetry event looks like as an OTel span: its name, kind,
  # attributes and error type. Pure functions of the event's prefix, measurements and
  # metadata; `Normandy.Telemetry.OpenTelemetry` does the span work. The mapping is the
  # table in `Normandy.Telemetry`, "OpenTelemetry GenAI mapping"; what has no GenAI
  # attribute goes under `normandy.*`.
  #
  # An error is named by its type only, never by its message: an LLMError's message can
  # embed provider output.

  alias Normandy.LLMError
  alias Normandy.TurnError

  @type prefix :: [atom()]
  @type attributes :: %{String.t() => String.t() | number() | boolean() | [String.t()]}

  @memory_operations %{
    "view" => "search_memory",
    "create" => "upsert_memory",
    "str_replace" => "update_memory",
    "insert" => "update_memory",
    "rename" => "update_memory",
    "delete" => "delete_memory"
  }

  @spec name(prefix(), map()) :: String.t()
  def name([:normandy, :agent, :run], meta), do: join("invoke_agent", meta[:agent_name])
  def name([:normandy, :agent, :llm_call], meta), do: join("chat", meta[:model])
  def name([:normandy, :llm, :request], meta), do: join("chat", meta[:model]) <> " request"
  def name([:normandy, :tool, :execute], meta), do: join("execute_tool", meta[:tool_name])
  def name([:normandy, :memory, :command], meta), do: join("memory", meta[:command])
  def name([:normandy, :hook], meta), do: join("hook", meta[:event])
  def name([:normandy, :a2a, :request], _meta), do: "a2a.request"
  def name([:normandy, :turn, :approval], _meta), do: "await_approval"

  def name([:normandy, :workflow, :run], meta),
    do: join("invoke_workflow", meta[:workflow_name] || meta[:orchestrator])

  @spec kind(prefix()) :: :client | :server | :internal
  def kind([:normandy, :agent, :llm_call]), do: :client
  def kind([:normandy, :llm, :request]), do: :client
  def kind([:normandy, :a2a, :request]), do: :server
  def kind(_prefix), do: :internal

  @spec start(prefix(), map()) :: attributes()
  def start(prefix, meta) do
    %{
      "gen_ai.operation.name" => operation(prefix, meta),
      "gen_ai.provider.name" => text(meta[:provider]),
      "gen_ai.request.model" => text(meta[:model]),
      "gen_ai.agent.name" => text(meta[:agent_name]),
      "gen_ai.conversation.id" => text(meta[:conversation_id]),
      "normandy.turn_id" => text(meta[:turn_id]),
      "normandy.session_id" => text(meta[:session_id])
    }
    |> Map.merge(start_of(prefix, meta))
    |> compact()
  end

  @spec stop(prefix(), map(), map()) :: attributes()
  def stop(prefix, measurements, meta) do
    prefix
    |> stop_of(measurements, meta)
    |> Map.merge(usage(meta))
    |> compact()
  end

  # The span's `error.type`, or nil for a span that did not fail. A failed tool, memory
  # command, A2A request or workflow ends in :stop with `status: :error`.
  @spec error_type(:stop | :exception, map()) :: String.t() | nil
  def error_type(:exception, %{reason: reason}), do: reason_type(reason)
  def error_type(:stop, %{status: :error} = meta), do: text(meta[:error_type]) || "_OTHER"
  def error_type(:stop, _meta), do: nil

  # Attributes of a span event: every scalar (or list of names) of the telemetry event.
  # Any other term is left out, since what it holds is not known here. `error` and `reason`
  # are reduced to their type: a custom compactor may return its error as a message.
  @spec point(map(), map()) :: attributes()
  def point(measurements, meta) do
    meta
    |> Map.merge(measurements)
    |> Map.new(fn {key, value} ->
      {"normandy." <> Atom.to_string(key), point_value(key, value)}
    end)
    |> compact()
  end

  defp point_value(key, value) when key in [:error, :reason] and not is_nil(value),
    do: reason_type(value)

  defp point_value(_key, value), do: scalar(value)

  defp operation([:normandy, :agent, :run], _meta), do: "invoke_agent"
  defp operation([:normandy, :agent, :llm_call], _meta), do: "chat"
  defp operation([:normandy, :llm, :request], _meta), do: "chat"
  defp operation([:normandy, :tool, :execute], _meta), do: "execute_tool"
  defp operation([:normandy, :workflow, :run], _meta), do: "invoke_workflow"
  defp operation([:normandy, :memory, :command], meta), do: @memory_operations[meta[:command]]
  defp operation(_prefix, _meta), do: nil

  defp start_of([:normandy, :agent, :run], meta), do: %{"normandy.resumed" => meta[:resumed]}

  defp start_of([:normandy, :agent, :llm_call], meta) do
    %{
      "gen_ai.request.stream" => meta[:stream],
      "gen_ai.request.max_tokens" => meta[:max_tokens],
      "gen_ai.request.temperature" => meta[:temperature],
      "gen_ai.request.reasoning.level" => text(meta[:effort]),
      "gen_ai.output.type" => if(meta[:structured_output], do: "json"),
      "server.address" => meta[:server_address],
      "normandy.iteration" => meta[:iteration],
      "normandy.purpose" => text(meta[:purpose]),
      "normandy.reask" => meta[:reask]
    }
  end

  defp start_of([:normandy, :llm, :request], meta) do
    %{
      "gen_ai.request.stream" => meta[:stream],
      "normandy.attempt" => meta[:attempt],
      "normandy.request_kind" => text(meta[:request_kind])
    }
  end

  defp start_of([:normandy, :tool, :execute], meta) do
    %{
      "gen_ai.tool.name" => text(meta[:tool_name]),
      "gen_ai.tool.call.id" => text(meta[:tool_call_id]),
      "gen_ai.tool.description" => text(meta[:tool_description]),
      "gen_ai.tool.type" => text(meta[:tool_type])
    }
  end

  defp start_of([:normandy, :memory, :command], meta) do
    %{
      "normandy.memory.command" => meta[:command],
      "normandy.memory.store" => text(meta[:store]),
      "normandy.memory.path" => text(meta[:path])
    }
  end

  defp start_of([:normandy, :hook], meta) do
    %{
      "normandy.hook.event" => text(meta[:event]),
      "normandy.hook.module" => text(meta[:hook]),
      "gen_ai.tool.name" => text(meta[:tool]),
      "gen_ai.tool.call.id" => text(meta[:tool_call_id])
    }
  end

  defp start_of([:normandy, :workflow, :run], meta) do
    %{
      "gen_ai.workflow.name" => text(meta[:workflow_name]),
      "normandy.orchestrator" => text(meta[:orchestrator]),
      "normandy.step_count" => meta[:step_count]
    }
  end

  defp start_of([:normandy, :a2a, :request], meta),
    do: %{"normandy.a2a.task_id" => text(meta[:task_id])}

  defp start_of([:normandy, :turn, :approval], meta) do
    %{
      "normandy.approval.tool_names" => scalar(meta[:tool_names]),
      "normandy.approval.count" => meta[:count]
    }
  end

  defp stop_of([:normandy, :agent, :run], measurements, meta) do
    %{
      # BaseAgent.run/3 learns the turn id inside the span.
      "normandy.turn_id" => text(meta[:turn_id]),
      "gen_ai.response.finish_reasons" => finish_reasons(meta),
      "normandy.llm_calls" => meta[:llm_calls],
      "normandy.iterations" => meta[:iterations],
      "normandy.stop_reason" => text(meta[:stop_reason]),
      "normandy.answer_source" => text(meta[:answer_source]),
      "normandy.approval_wait_s" => seconds(measurements[:approval_wait])
    }
  end

  defp stop_of([:normandy, :agent, :llm_call], _measurements, meta) do
    %{
      "gen_ai.response.id" => meta[:response_id],
      "gen_ai.response.model" => text(meta[:served_by]),
      "gen_ai.response.finish_reasons" => finish_reasons(meta),
      "gen_ai.response.time_to_first_chunk" => seconds(meta[:time_to_first_chunk]),
      "normandy.attempts" => meta[:attempts],
      "normandy.json_retries" => meta[:json_retries],
      "normandy.structured_fallback" => meta[:structured_fallback],
      "normandy.tool_call_count" => meta[:tool_call_count]
    }
  end

  defp stop_of([:normandy, :llm, :request], _measurements, meta) do
    %{
      "gen_ai.response.id" => meta[:response_id],
      "gen_ai.response.finish_reasons" => finish_reasons(meta)
    }
  end

  defp stop_of([:normandy, :memory, :command], measurements, meta) do
    %{
      # Only with `telemetry_include_paths: true`, and final only at :stop.
      "normandy.memory.namespace" => text(meta[:namespace]),
      "normandy.memory.bytes_read" => measurements[:bytes_read],
      "normandy.memory.bytes_written" => measurements[:bytes_written],
      "normandy.memory.cas_retries" => measurements[:cas_retries]
    }
  end

  defp stop_of([:normandy, :hook], _measurements, meta),
    do: %{"normandy.hook.result" => text(meta[:result])}

  defp stop_of([:normandy, :turn, :approval], _measurements, meta),
    do: %{"normandy.approval.outcome" => text(meta[:outcome])}

  defp stop_of(_prefix, _measurements, _meta), do: %{}

  # A failed call still bills tokens; they are on its LLMError.
  defp usage(%{reason: %LLMError{usage_counts: counts}}) when is_map(counts), do: usage(counts)

  defp usage(counts) do
    %{
      "gen_ai.usage.input_tokens" => counts[:input_tokens],
      "gen_ai.usage.output_tokens" => counts[:output_tokens],
      "gen_ai.usage.cache_read.input_tokens" => counts[:cache_read_input_tokens],
      "gen_ai.usage.cache_write.input_tokens" => counts[:cache_write_input_tokens]
    }
  end

  defp finish_reasons(%{finish_reason: reason}) when not is_nil(reason), do: [text(reason)]
  defp finish_reasons(_meta), do: nil

  defp reason_type(%LLMError{type: type}), do: text(type)
  defp reason_type(%TurnError{type: type}), do: text(type)
  defp reason_type(%module{} = reason) when is_exception(reason), do: text(module)
  defp reason_type(reason) when is_atom(reason) and not is_nil(reason), do: text(reason)

  defp reason_type(reason) when is_tuple(reason) and is_atom(elem(reason, 0)),
    do: reason |> elem(0) |> text()

  defp reason_type(_reason), do: "_OTHER"

  defp seconds(nil), do: nil
  defp seconds(native), do: native / System.convert_time_unit(1, :second, :native)

  defp scalar(value) when is_number(value) or is_boolean(value), do: value

  defp scalar([_ | _] = list) do
    names = Enum.map(list, &text/1)
    if Enum.all?(names), do: names
  end

  defp scalar(value), do: text(value)

  defp text(nil), do: nil
  defp text(value) when is_binary(value), do: value

  defp text(value) when is_atom(value),
    do: value |> Atom.to_string() |> String.replace_prefix("Elixir.", "")

  defp text(_value), do: nil

  defp join(operation, subject) do
    case text(subject) do
      nil -> operation
      name -> operation <> " " <> name
    end
  end

  defp compact(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)
end
