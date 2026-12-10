defmodule Normandy.Agents.ToolLoopCompactionTest do
  @moduledoc """
  `Compactor.WindowManager` (`:oldest_first`) inside one turn's tool loop: the tool
  results are "tool" messages, so the task is the turn's only user message. Compaction
  keeps the task and drops whole older rounds, and every request stays one the API
  accepts.
  """
  use ExUnit.Case, async: true

  alias Normandy.Agents.BaseAgent
  alias Normandy.Behaviours.Compactor.WindowManager, as: WMCompactor
  alias Normandy.Behaviours.Config
  alias Normandy.Components.AgentMemory
  alias Normandy.Test.{FakeClient, ReturnTool, TelemetryCapture, WireCheck}

  @rounds 8

  test "a long single-turn tool loop compacts mid-turn and every request stays wire-valid" do
    client =
      FakeClient.new(
        List.duplicate({:tool_calls, [{"big", %{}}, {"big", %{}}]}, @rounds) ++
          [{:text, "The disk filled up."}]
      )

    config =
      %{
        client: client,
        model: "m",
        name: "tool-loop-compaction-#{System.unique_integer([:positive])}",
        max_tokens: 1_000,
        behaviours: %Config{
          compactor: {WMCompactor, [context_window: 200_000, trigger_tokens: 6_000]}
        }
      }
      |> BaseAgent.init()
      |> BaseAgent.register_tool(%ReturnTool{name: "big", output: String.duplicate("x", 4_000)})

    ref = TelemetryCapture.attach([[:normandy, :agent, :compaction]], agent_name: config.name)

    assert {:ok, _config, %{chat_message: "The disk filled up."}} =
             BaseAgent.run(config, "Why did the service go down?")

    events = collect(ref)

    assert Enum.any?(events, fn {m, meta} ->
             meta.compacted and meta.mid_round and m.tokens_removed > 0
           end)

    requests = FakeClient.requests(client)
    assert length(requests) == @rounds + 1

    for request <- requests do
      WireCheck.assert_valid(request.messages)
      # Every request still carries the task.
      assert %{role: "user"} = first = hd(request.messages)
      assert inspect(first.content) =~ "Why did the service go down?"
    end

    # Compaction kept the requests small: the last one holds far fewer tool results
    # than the turn produced.
    results_sent =
      for %{role: "tool", content: blocks} <- List.last(requests).messages,
          block <- blocks,
          do: block

    assert length(results_sent) < 2 * @rounds
  end

  # The first compaction drops a large earlier turn and an after_compact hook injects a
  # text right after the task; later compactions keep the task, not only that text.
  test "an after_compact injection beside the task does not replace it" do
    client =
      FakeClient.new(
        List.duplicate({:tool_calls, [{"big", %{}}, {"big", %{}}]}, @rounds) ++
          [{:text, "The disk filled up."}]
      )

    earlier =
      AgentMemory.new_memory(nil)
      |> AgentMemory.initialize_turn()
      |> AgentMemory.add_message("user", "earlier question " <> String.duplicate("e", 30_000))
      |> AgentMemory.add_message("assistant", "earlier answer")

    config =
      %{
        client: client,
        model: "m",
        max_tokens: 1_000,
        behaviours: %Config{
          compactor: {WMCompactor, [context_window: 200_000, trigger_tokens: 6_000]},
          hooks: [
            {Normandy.Test.Hooks.Probe,
             [returns: [after_compact: {:inject, ["CONTEXT RESTORED"]}]]}
          ]
        }
      }
      |> BaseAgent.init()
      |> BaseAgent.register_tool(%ReturnTool{name: "big", output: String.duplicate("x", 4_000)})

    assert {:ok, _config, %{chat_message: "The disk filled up."}} =
             BaseAgent.run(%{config | memory: earlier}, "Why did the service go down?")

    requests = FakeClient.requests(client)
    assert length(requests) == @rounds + 1
    # The injection reached the model at least once.
    assert Enum.any?(requests, &(inspect(&1.messages) =~ "CONTEXT RESTORED"))

    for request <- requests do
      WireCheck.assert_valid(request.messages)
      assert inspect(hd(request.messages).content) =~ "Why did the service go down?"
    end
  end

  # run(config, nil) after the caller adds a question opens no new turn: the turn that
  # answered T1 goes on with T2. No request may carry T1 without T2.
  test "a question added to an answered turn stays in every later request" do
    client =
      FakeClient.new(
        [{:tool_calls, [{"small", %{}}]}, {:text, "ANS1"}] ++
          List.duplicate({:tool_calls, [{"big", %{}}]}, 6) ++ [{:text, "done"}]
      )

    config =
      %{
        client: client,
        model: "m",
        max_tokens: 500,
        max_tool_iterations: 1,
        behaviours: %Config{
          compactor: {WMCompactor, [context_window: 200_000, trigger_tokens: 3_000]}
        }
      }
      |> BaseAgent.init()
      |> BaseAgent.register_tool(%ReturnTool{name: "small", output: "ok"})
      |> BaseAgent.register_tool(%ReturnTool{name: "big", output: String.duplicate("x", 1_000)})

    {:ok, config, _} = BaseAgent.run(config, "T1 " <> String.duplicate("e", 8_000))

    config = %{
      config
      | max_tool_iterations: 20,
        memory: AgentMemory.add_message(config.memory, "user", "T2 current question")
    }

    assert {:ok, _config, _output} = BaseAgent.run(config, nil)

    for request <- Enum.drop(FakeClient.requests(client), 2) do
      WireCheck.assert_valid(request.messages)
      assert inspect(request.messages, limit: :infinity) =~ "T2 current question"
    end
  end

  # An after_compact hook's text lands after the loop's newest results. Later compactions
  # carry it forward rather than keeping every round after it, so the requests stay as
  # small as the first compaction left them.
  test "an after_compact injection does not stop later compactions" do
    rounds = 20

    client =
      FakeClient.new(
        List.duplicate({:tool_calls, [{"big", %{}}, {"big", %{}}]}, rounds) ++
          [{:text, "done"}]
      )

    config =
      %{
        client: client,
        model: "m",
        max_tokens: 1_000,
        max_tool_iterations: 50,
        behaviours: %Config{
          compactor: {WMCompactor, [context_window: 200_000, trigger_tokens: 6_000]},
          hooks: [
            {Normandy.Test.Hooks.Probe,
             [returns: [after_compact: {:inject, ["CONTEXT RESTORED"]}]]}
          ]
        }
      }
      |> BaseAgent.init()
      |> BaseAgent.register_tool(%ReturnTool{name: "big", output: String.duplicate("x", 4_000)})

    assert {:ok, _config, %{chat_message: "done"}} =
             BaseAgent.run(config, "Why did the service go down?")

    sizes =
      for request <- FakeClient.requests(client) do
        WireCheck.assert_valid(request.messages)
        assert inspect(hd(request.messages).content) =~ "Why did the service go down?"
        request.messages |> inspect(limit: :infinity, printable_limit: :infinity) |> byte_size()
      end

    # Before the first compaction the history reaches its largest; after it, no request
    # grows past twice that, however many rounds follow.
    largest_early = sizes |> Enum.take(3) |> Enum.max()
    assert length(sizes) == rounds + 1
    assert Enum.max(Enum.drop(sizes, 3)) < 2 * largest_early
  end

  # A large after_compact text: carried forward, the texts pile up after the task, until
  # the oldest of them are dropped rather than the task.
  test "a large after_compact text never pushes the task out" do
    rounds = 20

    client =
      FakeClient.new(
        List.duplicate({:tool_calls, [{"big", %{}}, {"big", %{}}]}, rounds) ++
          [{:text, "done"}]
      )

    text = "CONTEXT RESTORED " <> String.duplicate("c", 2_000)

    config =
      %{
        client: client,
        model: "m",
        max_tokens: 1_000,
        max_tool_iterations: 50,
        behaviours: %Config{
          compactor: {WMCompactor, [context_window: 200_000, trigger_tokens: 6_000]},
          hooks: [{Normandy.Test.Hooks.Probe, [returns: [after_compact: {:inject, [text]}]]}]
        }
      }
      |> BaseAgent.init()
      |> BaseAgent.register_tool(%ReturnTool{name: "big", output: String.duplicate("x", 4_000)})

    assert {:ok, _config, %{chat_message: "done"}} =
             BaseAgent.run(config, "Why did the service go down?")

    requests = FakeClient.requests(client)
    assert length(requests) == rounds + 1

    sizes =
      for request <- requests do
        WireCheck.assert_valid(request.messages)
        assert inspect(hd(request.messages).content) =~ "Why did the service go down?"
        request.messages |> inspect(limit: :infinity, printable_limit: :infinity) |> byte_size()
      end

    # The texts stop piling up: the last requests are no larger than the middle ones.
    assert Enum.max(Enum.take(sizes, -6)) <= Enum.max(Enum.slice(sizes, 6..13))
  end

  # A task over the low-water share by itself: an after_compact text after it does not
  # make the window start at the text.
  test "a task over the low-water share stays first beside an after_compact text" do
    rounds = 12

    client =
      FakeClient.new(
        List.duplicate({:tool_calls, [{"big", %{}}, {"big", %{}}]}, rounds) ++
          [{:text, "done"}]
      )

    config =
      %{
        client: client,
        model: "m",
        max_tokens: 1_000,
        max_tool_iterations: 50,
        behaviours: %Config{
          compactor: {WMCompactor, [context_window: 200_000, trigger_tokens: 6_000]},
          hooks: [
            {Normandy.Test.Hooks.Probe,
             [returns: [after_compact: {:inject, ["CONTEXT RESTORED"]}]]}
          ]
        }
      }
      |> BaseAgent.init()
      |> BaseAgent.register_tool(%ReturnTool{name: "big", output: String.duplicate("x", 4_000)})

    task = "Why did the service go down? " <> String.duplicate("L", 12_000)
    assert {:ok, _config, %{chat_message: "done"}} = BaseAgent.run(config, task)

    requests = FakeClient.requests(client)
    assert length(requests) == rounds + 1

    for request <- requests do
      WireCheck.assert_valid(request.messages)
      assert inspect(hd(request.messages).content) =~ "Why did the service go down?"
    end
  end

  defp collect(ref) do
    receive do
      {:telemetry, ^ref, measurements, metadata} -> [{measurements, metadata} | collect(ref)]
    after
      0 -> []
    end
  end
end
