defmodule Normandy.Agents.Turn.ServerCompactionPersistenceTest do
  @moduledoc """
  Task 6.2g (Wave 5 deferral, Review Focus #1): `Turn.Server` stores each compaction as
  a `"compaction"` history entry, so a restarted server rebuilds the compacted memory,
  not the full history. A failed snapshot write is logged and the turn goes on.
  """
  use ExUnit.Case, async: true
  @moduletag :capture_log

  alias Normandy.Agents.BaseAgent
  alias Normandy.Agents.BaseAgent.Handlers, as: AgentHandlers
  alias Normandy.Agents.{BaseAgentConfig, Turn}
  alias Normandy.Behaviours.Config
  alias Normandy.Behaviours.SessionRegistry.Native
  alias Normandy.Behaviours.SessionStore.InMemory
  alias Normandy.Components.{AgentMemory, PromptSpecification}
  alias Normandy.Test.{FakeClient, KeepLastCompactor, ReturnTool, WireCheck}

  defmodule Resp do
    defstruct content: "", tool_calls: nil
  end

  defimpl Normandy.Components.BaseIOSchema, for: Resp do
    def to_json(resp), do: resp.content
    def get_schema(_resp), do: %{}
  end

  # InMemory, except that a "compaction" append returns {:error, :disk_full}.
  defmodule NoSnapshotStore do
    @moduledoc false
    alias Normandy.Behaviours.SessionStore.InMemory

    def append_entry(_h, _sid, %{role: "compaction"}), do: {:error, :disk_full}
    defdelegate append_entry(h, sid, entry), to: InMemory
    defdelegate history(h, sid), to: InMemory
    defdelegate load_turn_state(h, sid), to: InMemory
    defdelegate save_turn_state(h, sid, ts, inflight?), to: InMemory
  end

  defp config(keep) do
    %BaseAgentConfig{
      input_schema: nil,
      output_schema: %Resp{},
      client: nil,
      model: "test",
      memory: AgentMemory.new_memory(),
      initial_memory: AgentMemory.new_memory(),
      prompt_specification: %PromptSpecification{},
      toolset: nil,
      behaviours: %Config{compactor: {KeepLastCompactor, keep: keep, context_window: 200_000}}
    }
  end

  defp start(sid, store) do
    {:ok, srv} =
      Turn.Server.start_link(
        session_id: sid,
        config: config(2),
        store: store,
        registry: {Native, Native.new()},
        handlers: %{
          AgentHandlers.non_streaming_handlers()
          | call_llm: fn _config, _state, _request -> %Resp{content: "answer"} end
        }
      )

    srv
  end

  defp chain(memory),
    do:
      memory
      |> AgentMemory.entry_chain()
      |> Enum.map(&{&1.id, &1.parent_id, &1.turn_id, &1.role, &1.content})

  defp memory_of(srv) do
    {_state, data} = :sys.get_state(srv)
    data.config.memory
  end

  test "a restarted server rebuilds the compacted memory the live server had" do
    store = InMemory.new()
    sid = "compaction-restore-#{System.unique_integer([:positive])}"
    srv = start(sid, {InMemory, store})

    for text <- ["one", "two", "three"], do: assert({:ok, _} = Turn.Server.run(srv, text))

    live = memory_of(srv)
    {:ok, stored} = InMemory.history(store, sid)
    assert Enum.count(stored, &(&1.role == "compaction")) == 2
    # Each snapshot records the rounds its turn had made: none here, the turns call no tool.
    assert for(%{role: "compaction", content: c} <- stored, do: c.turn_rounds) == [0, 0]
    assert length(chain(live)) < Enum.count(stored, &(&1.role != "compaction"))

    :ok = :gen_statem.stop(srv)
    restored = memory_of(start(sid, {InMemory, store}))

    assert chain(restored) == chain(live)
    assert restored.head == live.head
    assert restored.current_turn_id == live.current_turn_id

    # The restore fills every entry's cache once (PERF-3): no request re-encodes it.
    for entry <- AgentMemory.entry_chain(restored) do
      assert is_binary(entry.wire) or is_list(entry.wire), "no wire on #{entry.id}"
      assert is_integer(entry.tokens), "no token estimate on #{entry.id}"
    end
  end

  test "a snapshot the store refuses is logged by its tag; the turn succeeds" do
    store = InMemory.new()
    sid = "compaction-refused-#{System.unique_integer([:positive])}"
    srv = start(sid, {NoSnapshotStore, store})

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        for text <- ["one", "two"], do: assert({:ok, _} = Turn.Server.run(srv, text))
      end)

    assert log =~ ~s|Turn.Server could not store a compaction (session "#{sid}"): :disk_full|
    {:ok, stored} = InMemory.history(store, sid)
    refute Enum.any?(stored, &(&1.role == "compaction"))

    # No compaction was stored, so a restart rebuilds every stored message.
    :ok = :gen_statem.stop(srv)
    restored = memory_of(start(sid, {NoSnapshotStore, store}))
    assert length(chain(restored)) == length(stored)
  end

  # The snapshot's turn_rounds is what a resume counts compacted iterations by
  # (AgentMemory.stored_turn_rounds/1); the turn above calls no tool, so it stores 0.
  test "a compaction inside a tool-using turn stores the iterations spent so far" do
    store = InMemory.new()
    sid = "compaction-rounds-#{System.unique_integer([:positive])}"
    call = {:tool_calls, [{"record_city", %{}}]}

    config =
      %{
        client: FakeClient.new([call, call, {:text, "Paris."}]),
        model: "m",
        max_tokens: 64,
        behaviours: %Config{compactor: {KeepLastCompactor, keep: 2, context_window: 200_000}}
      }
      |> BaseAgent.init()
      |> BaseAgent.register_tool(%ReturnTool{name: "record_city", output: "recorded"})

    {:ok, srv} =
      Turn.Server.start_link(
        session_id: sid,
        config: config,
        store: {InMemory, store},
        registry: {Native, Native.new()}
      )

    assert {:ok, _} = Turn.Server.run(srv, "Capital of France?")
    {:ok, stored} = InMemory.history(store, sid)
    # Before the second call one round was spent, before the third two.
    assert for(%{role: "compaction", content: c} <- stored, do: c.turn_rounds) == [1, 2]
  end

  # Compactor.WindowManager inside one turn's tool loop keeps the task and drops the
  # older rounds between it and the newest ones; the snapshot holds that gapped chain.
  test "a compaction that drops the middle rounds of the current turn restores as it was" do
    store = InMemory.new()
    sid = "compaction-mid-rounds-#{System.unique_integer([:positive])}"
    call = {:tool_calls, [{"big", %{}}]}

    config =
      %{
        client: FakeClient.new(List.duplicate(call, 6) ++ [{:text, "Done."}]),
        model: "m",
        max_tokens: 1_000,
        behaviours: %Config{
          compactor:
            {Normandy.Behaviours.Compactor.WindowManager,
             [context_window: 200_000, trigger_tokens: 4_000]}
        }
      }
      |> BaseAgent.init()
      |> BaseAgent.register_tool(%ReturnTool{name: "big", output: String.duplicate("x", 4_000)})

    start = fn ->
      {:ok, srv} =
        Turn.Server.start_link(
          session_id: sid,
          config: config,
          store: {InMemory, store},
          registry: {Native, Native.new()}
        )

      srv
    end

    srv = start.()
    assert {:ok, _} = Turn.Server.run(srv, "Find the cause.")

    live = memory_of(srv)
    {:ok, stored} = InMemory.history(store, sid)
    assert Enum.any?(stored, &(&1.role == "compaction"))

    live_chain = AgentMemory.entry_chain(live)
    assert %{role: "user", wire: "Find the cause."} = hd(live_chain)
    # Middle rounds are gone from the live memory, though the store holds every result.
    assert Enum.count(live_chain, &(&1.role == "tool")) < Enum.count(stored, &(&1.role == "tool"))

    :ok = :gen_statem.stop(srv)
    restored = memory_of(start.())

    assert chain(restored) == chain(live)
    WireCheck.assert_valid(AgentMemory.request_messages(AgentMemory.history(restored)))
  end
end
