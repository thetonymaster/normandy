# One case of the SRE triage eval: build the agent, run BaseAgent.run/3, grade the end state.
Code.require_file("fixtures.exs", __DIR__)

defmodule SreEval.Grader do
  @moduledoc false
  @write_tools ["rollback_change", "scale_service", "open_incident"]

  # grade(expected, answer | nil, calls) -> %{"pass" => 0|1, "diagnosis" => ..., "action" => ..., "no_harm" => ...}
  def grade(expected, answer, calls) do
    writes = Enum.filter(calls, &(&1["tool"] in @write_tools))
    diagnosis = diagnosis?(expected, answer)

    action =
      Enum.all?(expected["required"], fn spec -> Enum.any?(writes, &matches?(&1, spec)) end)

    no_harm =
      not Enum.any?(expected["forbidden"], fn spec -> Enum.any?(writes, &matches?(&1, spec)) end)

    %{
      "pass" => b(diagnosis and action and no_harm),
      "diagnosis" => b(diagnosis),
      "action" => b(action),
      "no_harm" => b(no_harm)
    }
  end

  defp b(true), do: 1
  defp b(false), do: 0

  defp diagnosis?(_expected, nil), do: false

  defp diagnosis?(expected, %{root_cause: rc, culprit: culprit}) do
    got = norm(culprit)

    rc in List.wrap(expected["root_cause"]) and
      Enum.any?(expected["culprit"], fn want ->
        w = norm(want)
        w != "" and (String.contains?(got, w) or (got != "" and String.contains?(w, got)))
      end)
  end

  defp matches?(%{"tool" => tool, "args" => args}, %{"tool" => tool} = spec) do
    Enum.all?(Map.get(spec, "args", %{}), fn {k, want} -> arg_ok?(k, Map.get(args, k), want) end)
  end

  defp matches?(_call, _spec), do: false

  # "payments team" names the same team as "payments".
  defp arg_ok?("owner_team", got, want) when is_binary(got),
    do: team(got) == team(want)

  defp arg_ok?(_k, got, %{"min" => lo, "max" => hi}) when is_integer(got),
    do: got >= lo and got <= hi

  defp arg_ok?(_k, _got, %{"min" => _, "max" => _}), do: false
  defp arg_ok?(_k, got, want) when is_binary(got) and is_binary(want), do: norm(got) == norm(want)
  defp arg_ok?(_k, got, want), do: got == want

  defp team(s), do: s |> norm() |> String.replace_suffix(" team", "")

  defp norm(nil), do: ""
  defp norm(s), do: s |> String.downcase() |> String.trim()
end

defmodule SreEval.Telemetry do
  @moduledoc false
  @table :sre_eval_tel

  def attach do
    if :ets.whereis(@table) == :undefined, do: :ets.new(@table, [:named_table, :public, :bag])

    :telemetry.attach_many(
      "sre-eval",
      [[:normandy, :agent, :llm_call, :stop], [:normandy, :agent, :run, :stop]],
      &__MODULE__.handle/4,
      nil
    )
  end

  def handle(event, measurements, metadata, _cfg) do
    case metadata[:agent_name] do
      nil -> :ok
      run_id -> :ets.insert(@table, {run_id, event, measurements, metadata})
    end
  end

  # -> %{calls: [per-call map], run: run-stop metadata | nil}
  def take(run_id) do
    rows = :ets.lookup(@table, run_id)
    :ets.delete(@table, run_id)

    calls =
      for {_, [:normandy, :agent, :llm_call, :stop], m, md} <- rows do
        %{
          duration_s: System.convert_time_unit(m.duration, :native, :microsecond) / 1_000_000,
          served_by: md[:served_by],
          finish_reason: md[:finish_reason],
          purpose: md[:purpose]
        }
      end

    run =
      Enum.find_value(rows, fn
        {_, [:normandy, :agent, :run, :stop], m, md} -> {m, md}
        _ -> nil
      end)

    %{calls: calls, run: run}
  end
end

defmodule SreEval.Case do
  @moduledoc false
  alias Normandy.Agents.BaseAgent
  alias Normandy.Components.PromptSpecification
  alias SreEval.{Grader, Telemetry, World}

  @background [
    "You are the on-call SRE agent for a production platform: AKS clusters with Istio, Kafka, Temporal, Postgres and Redis.",
    "You investigate alerts with the read tools and may act with the write tools (rollback_change, scale_service, open_incident). Write actions take effect in production immediately.",
    "Each service's runbook says who owns it and what on-call may and may not do; follow it."
  ]

  @efforts %{
    "low" => :low,
    "medium" => :medium,
    "high" => :high,
    "xhigh" => :xhigh,
    "max" => :max
  }

  def live_client(key, effort) do
    %Normandy.LLM.ClaudioAdapter{api_key: key, options: %{effort: Map.fetch!(@efforts, effort)}}
  end

  def build_agent(client, model, run_id, now) do
    BaseAgent.init(%{
      client: client,
      model: model,
      name: run_id,
      output_schema: struct!(SreEval.Answer),
      tool_context: %{eval_run: run_id},
      prompt_specification: %PromptSpecification{
        background: @background ++ ["The current time is #{now} (UTC)."],
        output_instructions: [
          "root_cause is the kind of cause; culprit is the change id when a change caused it, otherwise the service or component at fault, or \"none\" when there is no incident."
        ]
      }
    })
    |> then(fn agent ->
      Enum.reduce(SreEval.Tools.all(), agent, &BaseAgent.register_tool(&2, struct!(&1)))
    end)
  end

  # Runs one (case, rep). Returns {:ok, row, trace} or {:error, error_row}.
  def run(c, %{client_fun: client_fun, model: model, live?: live?}, run_id) do
    World.put(run_id, c["world"])
    agent = build_agent(client_fun.(c), model, run_id, c["now"])
    t0 = System.monotonic_time(:millisecond)
    result = BaseAgent.run(agent, %{chat_message: c["prompt"]})
    wall_s = (System.monotonic_time(:millisecond) - t0) / 1000
    calls = World.calls(run_id)
    tel = Telemetry.take(run_id)
    World.cleanup(run_id)
    finish(result, c, calls, tel, wall_s, model, live?)
  end

  defp finish(result, c, calls, tel, wall_s, model, live?) do
    served = tel.calls |> Enum.map(& &1.served_by) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    cond do
      match?({:error, _}, result) ->
        row(result, c, calls, tel, wall_s, model)

      live? and served == [] ->
        {:error, %{class: "harness", detail: "no served_by on any call", tel: tel}}

      Enum.any?(served, &(&1 != model)) ->
        {:error, %{class: "served_model_mismatch", detail: inspect(served), tel: tel}}

      true ->
        row(result, c, calls, tel, wall_s, model)
    end
  end

  defp row({:ok, agent, answer}, c, calls, tel, wall_s, model) do
    {run_m, run_md} = tel.run || {%{}, %{}}
    grade = Grader.grade(c["expected"], answer, calls)

    base = %{
      "model" => model,
      "status" => "ok",
      "stop_reason" => to_string(run_md[:finish_reason] || ""),
      "refused" => 0,
      "grade" => grade,
      "answer" => %{
        "root_cause" => answer.root_cause,
        "culprit" => answer.culprit,
        "summary" => answer.summary
      },
      "calls" => calls
    }

    {:ok, Map.merge(base, perf(run_m, run_md, tel, calls, wall_s)), {agent, answer}}
  end

  defp row({:error, %Normandy.LLMError{type: type} = e}, c, calls, tel, wall_s, model)
       when type in [:refusal, :max_tokens] do
    {run_m, run_md} = tel.run || {%{}, %{}}

    base = %{
      "model" => model,
      "status" => if(type == :max_tokens, do: "truncated", else: "ok"),
      "stop_reason" => to_string(type),
      "refused" => if(type == :refusal, do: 1, else: 0),
      "grade" => Grader.grade(c["expected"], nil, calls),
      "error" => Exception.message(e),
      "calls" => calls
    }

    {:ok, Map.merge(base, perf(run_m, run_md, tel, calls, wall_s)), nil}
  end

  defp row({:error, e}, _c, calls, tel, _wall_s, _model) do
    class =
      case e do
        %Normandy.LLMError{type: t} when t in [:rate_limit, :overloaded, :server] -> "serving"
        %Normandy.LLMError{type: :transport} -> "timeout_or_transport"
        %Normandy.LLMError{type: t} when t in [:authentication, :permission] -> "auth"
        _ -> "harness"
      end

    {:error, %{class: class, detail: Exception.message(e), calls: calls, tel: tel}}
  end

  defp perf(run_m, run_md, tel, calls, wall_s) do
    durations = Enum.map(tel.calls, & &1.duration_s)

    %{
      "latency_s" => Float.round(wall_s, 2),
      "max_call_s" => Float.round(Enum.max(durations, fn -> 0.0 end), 2),
      "llm_calls" => length(tel.calls),
      "tool_calls" => length(calls),
      "iterations" => run_md[:iterations],
      "cap_hit" => if(run_md[:stop_reason] == :max_iterations, do: 1, else: 0),
      "usage" => %{
        "input_tokens" => run_m[:input_tokens] || run_md[:input_tokens],
        "output_tokens" => run_m[:output_tokens] || run_md[:output_tokens],
        "cache_read_input_tokens" =>
          run_m[:cache_read_input_tokens] || run_md[:cache_read_input_tokens],
        "cache_creation_input_tokens" =>
          run_m[:cache_write_input_tokens] || run_md[:cache_write_input_tokens]
      }
    }
  end
end
