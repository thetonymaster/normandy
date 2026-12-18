defmodule NormandyTest.Telemetry.OpenTelemetryAttributesTest do
  use ExUnit.Case, async: true

  alias Normandy.LLMError
  alias Normandy.Telemetry.OpenTelemetry.Attributes
  alias Normandy.TurnError

  test "memory commands map to the semconv operations" do
    prefix = [:normandy, :memory, :command]
    operation = &Attributes.start(prefix, %{command: &1})["gen_ai.operation.name"]

    assert Enum.map(~w(view create str_replace insert rename delete), operation) ==
             ~w(search_memory upsert_memory update_memory update_memory update_memory delete_memory)

    assert Attributes.name(prefix, %{command: nil}) == "memory"
    assert Attributes.start(prefix, %{command: nil}) == %{}
  end

  test "names the workflow, else its orchestrator" do
    prefix = [:normandy, :workflow, :run]
    assert Attributes.name(prefix, %{workflow_name: My.Flow}) == "invoke_workflow My.Flow"
    assert Attributes.name(prefix, %{orchestrator: :parallel}) == "invoke_workflow parallel"
  end

  test "native times become seconds" do
    second = System.convert_time_unit(1, :second, :native)
    meta = %{time_to_first_chunk: div(second, 2)}

    assert Attributes.stop([:normandy, :agent, :llm_call], %{}, meta) ==
             %{"gen_ai.response.time_to_first_chunk" => 0.5}
  end

  test "the finish reason is a one-element list on runs, calls and requests" do
    for prefix <- [[:agent, :run], [:agent, :llm_call], [:llm, :request]] do
      assert Attributes.stop([:normandy | prefix], %{}, %{finish_reason: "end_turn"}) ==
               %{"gen_ai.response.finish_reasons" => ["end_turn"]}
    end
  end

  test "error_type/2 names the failure and never its content" do
    types =
      for reason <- [
            %LLMError{type: :timeout, message: "m"},
            %TurnError{type: :task_down, reason: :x},
            %ArgumentError{message: "m"},
            :killed,
            {:shutdown, "m"},
            "m"
          ],
          do: Attributes.error_type(:exception, %{reason: reason})

    assert types == ~w(timeout task_down ArgumentError killed shutdown _OTHER)
    assert Attributes.error_type(:stop, %{status: :error, error_type: :timeout}) == "timeout"
    assert Attributes.error_type(:stop, %{status: :error}) == "_OTHER"
    assert Attributes.error_type(:stop, %{status: :ok}) == nil
  end

  test "point/2 keeps scalars and name lists, and leaves other terms out" do
    meta = %{guards: [My.Guard], violations: [%{path: []}], agent_name: nil}

    assert Attributes.point(%{count: 1}, meta) ==
             %{"normandy.count" => 1, "normandy.guards" => ["My.Guard"]}
  end

  test "point/2 reduces error and reason to a type, never a message" do
    types =
      for value <- [
            "summary failed: secret",
            ["secret"],
            {:summary_failed, "secret"},
            %LLMError{type: :timeout, message: "secret"},
            :policy,
            nil
          ] do
        point = Attributes.point(%{}, %{error: value, reason: value})
        assert point["normandy.error"] == point["normandy.reason"]
        point["normandy.error"]
      end

    assert types == ["_OTHER", "_OTHER", "summary_failed", "timeout", "policy", nil]
  end
end
