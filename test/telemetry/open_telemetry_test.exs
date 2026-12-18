defmodule NormandyTest.Telemetry.OpenTelemetryTest do
  @moduledoc """
  The shipped bridge, checked on the spans the OTel SDK exports. `:telemetry` handlers and
  the exporter are global, so this is not async.
  """
  use ExUnit.Case, async: false

  require Record

  alias Normandy.Agents.{BaseAgent, Turn}
  alias Normandy.Behaviours.PolicyEngine.Ruleset
  alias Normandy.Behaviours.SessionRegistry.Native
  alias Normandy.Behaviours.SessionStore.InMemory
  alias Normandy.Coordination.Reactive
  alias Normandy.LLMError
  alias Normandy.Telemetry.OpenTelemetry, as: Bridge
  alias Normandy.Test.{FakeClient, FakeTool, StubClient}
  alias Normandy.Tools.Toolset

  @moduletag :capture_log

  Record.defrecordp(
    :span,
    Record.extract(:span, from_lib: "opentelemetry/include/otel_span.hrl")
  )

  setup do
    :ok = :otel_simple_processor.set_exporter(:otel_exporter_pid, self())
    :ok = Bridge.attach()
    on_exit(&Bridge.detach/0)
  end

  defp agent(client, opts \\ []) do
    [client: client, model: "test-model", name: "helper", toolset: Toolset.new([%FakeTool{}])]
    |> Keyword.merge(opts)
    |> BaseAgent.init()
  end

  defp tool_then_answer do
    FakeClient.new([
      {:tool_calls, [{"weather", %{"city" => "Lima"}}]},
      {:text, "secret answer", usage: %{"input_tokens" => 10, "output_tokens" => 4}}
    ])
  end

  # Runs `fun` under a span named "caller", so what it starts has a parent to nest under.
  defp under_caller(fun) do
    ctx = :otel_ctx.get_current()
    tracer = :opentelemetry.get_tracer(:test)
    caller = :otel_tracer.start_span(ctx, tracer, "caller", %{})
    token = :otel_ctx.attach(:otel_tracer.set_current_span(ctx, caller))
    result = fun.()
    :otel_ctx.detach(token)
    :otel_span.end_span(caller)
    result
  end

  # Every span exported up to and including the first one named `last`.
  defp spans_until(last, acc \\ []) do
    receive do
      {:span, record} when Record.is_record(record, :span) ->
        acc = [to_map(record) | acc]
        if hd(acc).name == last, do: Enum.reverse(acc), else: spans_until(last, acc)
    after
      2000 -> flunk("no span #{inspect(last)}; got #{inspect(Enum.map(acc, & &1.name))}")
    end
  end

  defp to_map(record) do
    %{
      name: span(record, :name),
      id: span(record, :span_id),
      parent: span(record, :parent_span_id),
      trace: span(record, :trace_id),
      kind: span(record, :kind),
      status: span(record, :status),
      nanos: span(record, :end_time) - span(record, :start_time),
      attributes: record |> span(:attributes) |> :otel_attributes.map(),
      events:
        for event <- record |> span(:events) |> :otel_events.list() do
          {:event, _time, name, attributes} = event
          {name, :otel_attributes.map(attributes)}
        end
    }
  end

  defp one!(spans, name) do
    assert [span] = Enum.filter(spans, &(&1.name == name))
    span
  end

  describe "a run" do
    test "nests llm calls, requests and tools under the run, in the caller's trace" do
      under_caller(fn -> BaseAgent.run!(agent(tool_then_answer()), %{chat_message: "hi"}) end)

      spans = spans_until("caller")
      caller = one!(spans, "caller")
      run = one!(spans, "invoke_agent helper")
      tool = one!(spans, "execute_tool weather")
      assert [_, _] = calls = Enum.filter(spans, &(&1.name == "chat test-model"))

      assert run.parent == caller.id
      assert tool.parent == run.id
      assert Enum.all?(calls, &(&1.parent == run.id))
      assert spans |> Enum.map(& &1.trace) |> Enum.uniq() == [caller.trace]
      assert {run.kind, hd(calls).kind} == {:internal, :client}
      assert :otel_ctx.get_current() == %{}
    end

    test "carries the GenAI attributes and no message content" do
      BaseAgent.run!(agent(tool_then_answer(), max_tokens: 50), %{chat_message: "secret question"})

      spans = spans_until("invoke_agent helper")
      run = one!(spans, "invoke_agent helper")
      tool = one!(spans, "execute_tool weather")
      call = spans |> Enum.filter(&(&1.name == "chat test-model")) |> List.last()

      assert %{
               "gen_ai.operation.name" => "invoke_agent",
               "gen_ai.agent.name" => "helper",
               "gen_ai.request.model" => "test-model",
               "normandy.llm_calls" => 2,
               "normandy.turn_id" => _
             } = run.attributes

      assert %{
               "gen_ai.operation.name" => "chat",
               "gen_ai.request.max_tokens" => 50,
               "gen_ai.usage.input_tokens" => 10,
               "gen_ai.usage.output_tokens" => 4
             } = call.attributes

      assert %{
               "gen_ai.operation.name" => "execute_tool",
               "gen_ai.tool.name" => "weather",
               "gen_ai.tool.type" => "function"
             } = tool.attributes

      refute inspect(spans, limit: :infinity) =~ "secret"
      refute inspect(spans, limit: :infinity) =~ "Lima"
    end

    test "lasts as long as the event measured" do
      handler = {__MODULE__, :duration}
      :telemetry.attach(handler, [:normandy, :agent, :run, :stop], &__MODULE__.forward/4, self())
      on_exit(fn -> :telemetry.detach(handler) end)

      BaseAgent.run!(agent(tool_then_answer()), %{chat_message: "hi"})

      assert_receive {:duration, duration}
      assert one!(spans_until("invoke_agent helper"), "invoke_agent helper").nanos == duration
    end
  end

  def forward(_event, %{duration: duration}, _meta, pid), do: send(pid, {:duration, duration})

  describe "failures" do
    test "a failed call is an error named by type, without its message" do
      error = %LLMError{
        type: :rate_limit,
        message: "secret detail",
        usage_counts: %{input_tokens: 7}
      }

      client = FakeClient.new([{:error, error}])

      assert {:error, %LLMError{}} = BaseAgent.run(agent(client), %{chat_message: "hi"})

      spans = spans_until("invoke_agent helper")
      call = one!(spans, "chat test-model")

      assert call.attributes["error.type"] == "rate_limit"
      assert call.attributes["gen_ai.usage.input_tokens"] == 7
      assert call.status == {:status, :error, "rate_limit"}
      assert one!(spans, "invoke_agent helper").attributes["error.type"] == "rate_limit"
      refute inspect(spans, limit: :infinity) =~ "secret"
    end

    test "a killed run is an event on the coordinator's span, and tracing goes on" do
      stuck = agent(%StubClient{reply: fn _model -> Process.sleep(:infinity) end}, name: "stuck")

      under_caller(fn ->
        Reactive.race([stuck, agent(FakeClient.new([{:text, "done"}]))], %{chat_message: "hi"})
      end)

      caller = "caller" |> spans_until() |> one!("caller")

      assert {"normandy.agent.run.killed", %{"normandy.agent_name" => "stuck"}} =
               List.keyfind(caller.events, "normandy.agent.run.killed", 0)

      BaseAgent.run!(agent(FakeClient.new([{:text, "ok"}])), %{chat_message: "hi"})
      assert [_ | _] = spans_until("invoke_agent helper")
    end

    test "an event the bridge cannot handle is logged and does not detach it" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          :telemetry.execute([:normandy, :agent, :run, :start], %{}, %{agent_name: "secret"})
        end)

      assert log =~ "OpenTelemetry bridge failed on [:normandy, :agent, :run, :start]"
      refute log =~ "secret"

      BaseAgent.run!(agent(FakeClient.new([{:text, "ok"}])), %{chat_message: "hi"})
      assert [_ | _] = spans_until("invoke_agent helper")
    end

    test "a span that started before attach/0 is skipped" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          :telemetry.execute([:normandy, :hook, :stop], %{monotonic_time: 1}, %{
            telemetry_span_context: make_ref()
          })
        end)

      refute log =~ "bridge failed"
      refute_received {:span, _}
    end
  end

  test "an approval is a span under the run, and the work after it stays under the run" do
    config =
      agent(tool_then_answer(),
        behaviours: %Normandy.Behaviours.Config{
          policy: {Ruleset, rules: [], default_action: :require_approval}
        }
      )

    test = self()

    {:ok, server} =
      Turn.Server.start_link(
        session_id: "otel-#{System.unique_integer([:positive])}",
        config: config,
        store: {InMemory, InMemory.new()},
        registry: {Native, Native.new()},
        subscriber: fn event, meta -> send(test, {event, meta}) end
      )

    run = Task.async(fn -> Turn.Server.run(server, %{chat_message: "hi"}) end)
    assert_receive {:awaiting_approval, _meta}, 2000
    [%{id: id}] = :sys.get_state(server) |> elem(1) |> then(& &1.turn_state.parked_calls)
    under_caller(fn -> Turn.Server.approve(server, %{id => :approve}) end)
    assert {:ok, _} = Task.await(run)

    spans = spans_until("invoke_agent helper")
    run = one!(spans, "invoke_agent helper")
    approval = one!(spans, "await_approval")

    assert approval.parent == run.id
    assert approval.attributes["normandy.approval.outcome"] == "approved"
    assert one!(spans, "execute_tool weather").parent == run.id

    assert spans
           |> Enum.filter(&(&1.name == "chat test-model"))
           |> Enum.all?(&(&1.parent == run.id))

    assert run.attributes["normandy.approval_wait_s"] > 0
  end

  test "attach/0 and detach/0 say when there is nothing to do" do
    assert Bridge.attach() == {:error, :already_exists}
    assert Bridge.detach() == :ok
    assert Bridge.detach() == {:error, :not_found}
  end

  test "every documented event is bridged or left out on purpose" do
    unbridged = [
      [:normandy, :turn, :unavailable],
      [:normandy, :resume_reaper, :sweep],
      [:normandy, :agent_pool, :checkout],
      [:normandy, :circuit_breaker, :state_change],
      [:normandy, :session_registry, :ownership_lost]
    ]

    {:docs_v1, _, _, _, %{"en" => moduledoc}, _, _} = Code.fetch_docs(Normandy.Telemetry)

    documented =
      for [_, names] <- Regex.scan(~r/^### `\[([^\]]+)\]`/m, moduledoc) do
        names
        |> String.split([", ", " | "])
        |> Enum.map(&(&1 |> String.trim_leading(":") |> String.to_existing_atom()))
      end
      |> Enum.map(&(&1 -- ([:start, :stop] -- if(:start in &1, do: [:exception], else: []))))

    bridged =
      for %{id: "normandy-opentelemetry", event_name: event} <-
            :telemetry.list_handlers([:normandy]) do
        if List.last(event) in [:start, :stop], do: Enum.drop(event, -1), else: event
      end

    assert documented -- (bridged ++ unbridged) == []
  end
end
