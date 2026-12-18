defmodule Normandy.Behaviours.CompactorTest do
  use ExUnit.Case, async: true

  alias Normandy.Behaviours.Compactor
  alias Normandy.Test.StubClient
  alias Normandy.Test.WireCheck

  describe "NoOp default" do
    test "returns the acc unchanged and reports compacted: false" do
      acc = %{memory: :untouched, model: "claude-3-5-sonnet-20241022"}
      ctx = %{model: "claude-3-5-sonnet-20241022", window: 200_000}

      assert {^acc, meta} = Compactor.NoOp.maybe_compact(acc, ctx, [])
      assert meta.compacted == false
    end

    test "ignores ctx and opts entirely (never inspects the window)" do
      acc = :anything

      assert {:anything, %{compacted: false}} =
               Compactor.NoOp.maybe_compact(acc, %{model: nil, window: nil}, foo: :bar)
    end

    test "implements the Compactor behaviour" do
      behaviours = Compactor.NoOp.module_info(:attributes)[:behaviour] || []
      assert Normandy.Behaviours.Compactor in behaviours
    end
  end

  describe "WindowManager impl" do
    alias Normandy.Behaviours.Compactor.WindowManager, as: WMCompactor
    alias Normandy.Components.AgentMemory

    defp mem_with(messages) do
      Enum.reduce(messages, AgentMemory.new_memory(nil), fn {role, content}, m ->
        AgentMemory.add_message(m, role, content)
      end)
    end

    test "meta.dropped holds the removed entries, oldest first; kept entries keep their ids" do
      msgs = for i <- 1..40, do: {"user", "message number #{i} padding"}
      acc = %{memory: mem_with(msgs)}

      {result, meta} =
        WMCompactor.maybe_compact(acc, %{model: "m", window: 80}, reserved_tokens: 16)

      before = AgentMemory.entry_chain(acc.memory)
      kept = AgentMemory.entry_chain(result.memory)

      assert meta.compacted
      assert meta.dropped == Enum.take(before, length(before) - length(kept))
      assert Enum.map(kept, & &1.id) == before |> Enum.take(-length(kept)) |> Enum.map(& &1.id)
    end

    test "a kept message loses its thinking but keeps its id, and is not in meta.dropped" do
      thinking = [%{"type" => "thinking", "thinking" => "p", "signature" => "s"}]
      msgs = for i <- 1..40, do: {"user", "message number #{i} padding"}

      memory =
        msgs
        |> mem_with()
        |> AgentMemory.add_message("assistant", %Normandy.Agents.ToolCallResponse{
          content: "answer",
          thinking: thinking
        })

      acc = %{memory: memory}
      last_id = memory.head

      {result, meta} =
        WMCompactor.maybe_compact(acc, %{model: "m", window: 80}, reserved_tokens: 16)

      assert meta.compacted
      assert result.memory.head == last_id

      assert %Normandy.Agents.ToolCallResponse{content: "answer", thinking: []} =
               result.memory.entries[last_id].content

      refute Enum.any?(meta.dropped, &(&1.id == last_id))
    end

    test "meta.thinking_stripped counts the kept messages that lost their thinking" do
      thinking = [%{"type" => "thinking", "thinking" => "p", "signature" => "s"}]

      memory =
        for(i <- 1..40, do: {"user", "message number #{i} padding"})
        |> mem_with()
        |> AgentMemory.add_message("assistant", %Normandy.Agents.ToolCallResponse{
          content: "answer",
          thinking: thinking
        })

      assert {_, %{compacted: true, thinking_stripped: 1}} =
               WMCompactor.maybe_compact(%{memory: memory}, %{model: "m", window: 80},
                 reserved_tokens: 16
               )

      assert {_, %{compacted: false, thinking_stripped: 0}} =
               WMCompactor.maybe_compact(%{memory: memory}, %{model: "m", window: 200_000},
                 reserved_tokens: 16
               )
    end

    test "nothing removed: meta.dropped is []" do
      acc = %{memory: mem_with([{"user", "short"}, {"assistant", "ok"}]), max_tokens: 1_000}
      {_result, meta} = WMCompactor.maybe_compact(acc, %{model: "m", window: 200_000}, [])
      assert meta.dropped == []
    end

    test ":summarize reports the summarized entries as dropped, never the summary" do
      msgs = for i <- 1..10, do: {"user", "message number #{i} in this test conversation padding"}

      acc = %{
        memory: mem_with(msgs),
        client: %Normandy.Test.MockSummarizerClient{summary_response: "a short summary"},
        model: "m"
      }

      {result, meta} =
        WMCompactor.maybe_compact(acc, %{model: "m", window: 80},
          strategy: :summarize,
          reserved_tokens: 64
        )

      before = AgentMemory.entry_chain(acc.memory)
      [summary | kept] = AgentMemory.entry_chain(result.memory)

      refute summary.id in Enum.map(before, & &1.id)
      assert meta.dropped == Enum.take(before, length(before) - length(kept))
      assert Enum.map(kept, & &1.id) == before |> Enum.take(-length(kept)) |> Enum.map(& &1.id)
    end

    test ":summarize with no client raises naming :client" do
      msgs = for i <- 1..10, do: {"user", "message number #{i} in this test conversation padding"}
      acc = %{memory: mem_with(msgs), model: "m"}

      assert_raise ArgumentError, ~r/:client/, fn ->
        WMCompactor.maybe_compact(acc, %{model: "m", window: 80},
          strategy: :summarize,
          reserved_tokens: 64
        )
      end
    end

    defp history_acc(max_tokens) do
      msgs =
        for i <- 1..40,
            do:
              {if(rem(i, 2) == 1, do: "user", else: "assistant"),
               String.duplicate("x", 600) <> "#{i}"}

      %{memory: mem_with(msgs), max_tokens: max_tokens}
    end

    test "reserves the agent's max_tokens for the answer by default" do
      {_acc, meta} = WMCompactor.maybe_compact(history_acc(16_000), %{window: 20_000}, [])

      # 20_000 window - 16_000 reserved = 4_000 tokens of history at most
      assert meta.compacted
      assert meta.tokens_after <= 4_000
    end

    test "an explicit :reserved_tokens wins" do
      {_acc, meta} =
        WMCompactor.maybe_compact(history_acc(16_000), %{window: 20_000}, reserved_tokens: 1_000)

      assert meta.tokens_after > 4_000
    end

    test "a reserve that leaves no room for history raises naming both numbers" do
      assert_raise ArgumentError, ~r/reserved_tokens \(16000\).*context window \(8000\)/, fn ->
        WMCompactor.maybe_compact(history_acc(16_000), %{window: 8_000}, [])
      end
    end

    test "a pinned :context_window wins over the window in ctx" do
      {_acc, meta} =
        WMCompactor.maybe_compact(history_acc(16_000), %{window: 8_000}, context_window: 20_000)

      # 20_000 pinned - 16_000 reserved = 4_000 tokens of history at most
      assert meta.compacted
      assert meta.tokens_after <= 4_000
    end

    test "the 1.x :max_tokens pin raises, naming :context_window" do
      assert_raise ArgumentError,
                   "Compactor.WindowManager: the :max_tokens option was renamed to " <>
                     ":context_window in 2.0 (the model's context window in tokens); see " <>
                     "MIGRATING-2.0.md §22",
                   fn ->
                     WMCompactor.maybe_compact(history_acc(16_000), %{window: 20_000},
                       max_tokens: 20_000
                     )
                   end
    end

    test "a pinned :context_window that is not a positive integer raises, naming it" do
      for bad <- [nil, 0, "200000"] do
        assert_raise ArgumentError,
                     "Compactor.WindowManager: :context_window must be a positive integer " <>
                       "(the model's context window in tokens), got: #{inspect(bad)}",
                     fn ->
                       WMCompactor.maybe_compact(history_acc(16_000), %{window: 20_000},
                         context_window: bad
                       )
                     end
      end
    end

    test "an acc without :max_tokens and no :reserved_tokens raises, not KeyError" do
      acc = %{memory: mem_with([{"user", "hi"}])}

      assert_raise ArgumentError,
                   "Compactor.WindowManager: the agent config has no :max_tokens to reserve " <>
                     "for the answer; pass :reserved_tokens in the compactor opts",
                   fn -> WMCompactor.maybe_compact(acc, %{window: 20_000}, []) end
    end

    test "an acc whose max_tokens is nil raises, naming it" do
      assert_raise ArgumentError,
                   "Compactor.WindowManager: the agent's max_tokens is the default " <>
                     ":reserved_tokens and must be a positive integer, got: nil; set it, or " <>
                     "pass :reserved_tokens in the compactor opts",
                   fn -> WMCompactor.maybe_compact(history_acc(nil), %{window: 20_000}, []) end
    end

    test "a :reserved_tokens that is not a non-negative integer raises, naming it" do
      assert_raise ArgumentError,
                   "Compactor.WindowManager: :reserved_tokens must be a non-negative " <>
                     "integer, got: nil",
                   fn ->
                     WMCompactor.maybe_compact(history_acc(16_000), %{window: 20_000},
                       reserved_tokens: nil
                     )
                   end
    end

    test "no window in ctx and no explicit max_tokens → skips, reason :no_window" do
      acc = %{memory: mem_with([{"user", "hi"}])}

      assert {^acc, %{compacted: false, reason: :no_window}} =
               WMCompactor.maybe_compact(acc, %{model: "mystery", window: nil}, [])
    end

    test "conversation under the window is left untouched" do
      acc = %{memory: mem_with([{"user", "short"}, {"assistant", "ok"}]), max_tokens: 1_000}

      assert {result, meta} =
               WMCompactor.maybe_compact(acc, %{model: "m", window: 200_000}, [])

      assert meta.compacted == false
      assert AgentMemory.history(result.memory) == AgentMemory.history(acc.memory)
    end

    test "the system prompt and tools the next call sends count against the window (AX-12)" do
      msgs = for i <- 1..10, do: {"user", "message number #{i} padding"}
      acc = %{memory: mem_with(msgs)}
      before = Normandy.Context.WindowManager.estimate_conversation_tokens(acc.memory)
      window = before + 100

      ctx = %{model: "m", window: window}

      assert {_, %{compacted: false}} =
               WMCompactor.maybe_compact(acc, Map.put(ctx, :prompt_tokens, 50),
                 reserved_tokens: 16
               )

      assert {result, %{compacted: true} = meta} =
               WMCompactor.maybe_compact(acc, Map.put(ctx, :prompt_tokens, 150),
                 reserved_tokens: 16
               )

      assert meta.tokens_after <= window - 16 - 150
      assert length(AgentMemory.history(result.memory)) < length(msgs)
    end

    test "a prompt larger than the window leaves the newest message" do
      acc = %{memory: mem_with(for i <- 1..5, do: {"user", "message #{i}"})}

      assert {result, %{compacted: true}} =
               WMCompactor.maybe_compact(acc, %{model: "m", window: 100, prompt_tokens: 500},
                 reserved_tokens: 16
               )

      assert [_ | _] = AgentMemory.history(result.memory)
    end

    # A long tool loop: every round adds a few messages. Cutting back to exactly the
    # budget left the next round over it again, so each boundary compacted (stripping
    # thinking and rewriting the prompt cache every round).
    test ":oldest_first leaves room, so the next small round does not compact again" do
      round = fn m, i ->
        m
        |> AgentMemory.add_message("user", String.duplicate("u", 400) <> "#{i}")
        |> AgentMemory.add_message("assistant", String.duplicate("a", 400) <> "#{i}")
      end

      acc = %{memory: Enum.reduce(1..30, AgentMemory.new_memory(nil), &round.(&2, &1))}
      ctx = %{model: "m", window: 2_000}

      assert {acc, %{compacted: true}} = WMCompactor.maybe_compact(acc, ctx, reserved_tokens: 0)

      {_, compactions} =
        Enum.reduce(31..35, {acc, 0}, fn i, {acc, n} ->
          {acc, meta} =
            WMCompactor.maybe_compact(%{acc | memory: round.(acc.memory, i)}, ctx,
              reserved_tokens: 0
            )

          {acc, if(meta.compacted, do: n + 1, else: n)}
        end)

      # Five more rounds, each on top of the last, fit in the room the first
      # compaction left.
      assert compactions == 0
    end

    # One turn: the task, then `rounds` tool rounds stored as BaseAgent stores them (an
    # assistant ToolCallResponse with tool calls, then one "tool" entry per ToolResult).
    defp tool_loop(rounds, output) do
      task =
        AgentMemory.new_memory(nil)
        |> AgentMemory.initialize_turn()
        |> AgentMemory.add_message("user", "investigate the outage")

      Enum.reduce(1..rounds, task, fn i, m ->
        calls = [
          %Normandy.Components.ToolCall{id: "r#{i}a", name: "big", input: %{}},
          %Normandy.Components.ToolCall{id: "r#{i}b", name: "big", input: %{}}
        ]

        m
        |> AgentMemory.add_message("assistant", %Normandy.Agents.ToolCallResponse{
          content: "round #{i}",
          tool_calls: calls
        })
        |> AgentMemory.add_message("tool", %Normandy.Components.ToolResult{
          tool_call_id: "r#{i}a",
          output: output
        })
        |> AgentMemory.add_message("tool", %Normandy.Components.ToolResult{
          tool_call_id: "r#{i}b",
          output: output
        })
      end)
    end

    defp request_messages(memory),
      do: memory |> AgentMemory.history() |> AgentMemory.request_messages()

    test ":oldest_first drops whole older tool rounds of the current turn, keeping its task" do
      acc = %{memory: tool_loop(6, String.duplicate("x", 4_000))}
      before = AgentMemory.entry_chain(acc.memory)
      [task | _] = before

      assert {acc2, meta} =
               WMCompactor.maybe_compact(acc, %{model: "m", window: 200_000},
                 trigger_tokens: 6_000,
                 reserved_tokens: 0
               )

      assert meta.compacted
      kept = AgentMemory.entry_chain(acc2.memory)
      assert hd(kept).id == task.id
      assert meta.tokens_after <= 3_000
      # The newest round is kept whole; the entry after the task is an assistant.
      assert Enum.map(Enum.take(kept, -3), & &1.id) == Enum.map(Enum.take(before, -3), & &1.id)
      assert %{role: "assistant"} = Enum.at(kept, 1)
      # Same-turn messages were removed, so the task budget hears about them.
      assert meta.tokens_removed == meta.tokens_before - meta.tokens_after
      WireCheck.assert_valid(request_messages(acc2.memory))
    end

    test ":oldest_first keeps the newest tool round even when it alone is over the low-water share" do
      acc = %{memory: tool_loop(4, String.duplicate("x", 8_000))}
      before = AgentMemory.entry_chain(acc.memory)

      assert {acc2, %{compacted: true}} =
               WMCompactor.maybe_compact(acc, %{model: "m", window: 200_000},
                 trigger_tokens: 6_000,
                 reserved_tokens: 0
               )

      # The task and the newest round (its assistant message and both results).
      assert Enum.map(AgentMemory.entry_chain(acc2.memory), & &1.id) ==
               Enum.map([hd(before) | Enum.take(before, -3)], & &1.id)

      WireCheck.assert_valid(request_messages(acc2.memory))
    end

    # The iteration-cap notice is a user message after the last batch: a window starting
    # there kept the notice alone, without the task or a single tool result.
    test ":oldest_first keeps the task and the newest round before the iteration-cap notice" do
      memory =
        tool_loop(6, String.duplicate("x", 4_000))
        |> AgentMemory.add_message("user", "You have reached the tool-call limit; answer now.")

      before = AgentMemory.entry_chain(memory)

      assert {acc2, %{compacted: true}} =
               WMCompactor.maybe_compact(%{memory: memory}, %{model: "m", window: 200_000},
                 trigger_tokens: 6_000,
                 reserved_tokens: 0
               )

      kept = AgentMemory.entry_chain(acc2.memory)
      assert hd(kept).id == hd(before).id
      assert Enum.map(Enum.take(kept, -4), & &1.id) == Enum.map(Enum.take(before, -4), & &1.id)
      WireCheck.assert_valid(request_messages(acc2.memory))
    end

    test ":oldest_first drops an earlier turn whole and the current turn's older rounds" do
      earlier =
        AgentMemory.new_memory(nil)
        |> AgentMemory.initialize_turn()
        |> AgentMemory.add_message("user", "earlier question")
        |> AgentMemory.add_message("assistant", "earlier answer")

      loop = tool_loop(6, String.duplicate("x", 4_000))

      memory =
        Enum.reduce(
          AgentMemory.entry_chain(loop),
          AgentMemory.initialize_turn(earlier),
          &AgentMemory.add_message(&2, &1.role, &1.content)
        )

      current = AgentMemory.get_current_turn_id(memory)

      assert {acc2, meta} =
               WMCompactor.maybe_compact(%{memory: memory}, %{model: "m", window: 200_000},
                 trigger_tokens: 6_000,
                 reserved_tokens: 0
               )

      assert meta.compacted
      kept = AgentMemory.entry_chain(acc2.memory)
      assert Enum.all?(kept, &(&1.turn_id == current))
      assert %{role: "user", content: "investigate the outage"} = hd(kept)
      assert Enum.any?(meta.dropped, &(&1.content == "earlier answer"))
      # Only this turn's dropped rounds count against the task budget.
      assert meta.tokens_removed ==
               meta.dropped
               |> Enum.filter(&(&1.turn_id == current))
               |> Enum.map(&AgentMemory.entry_tokens/1)
               |> Enum.sum()

      assert meta.tokens_removed > 0
      WireCheck.assert_valid(request_messages(acc2.memory))
    end

    defp one_round(memory, id, output) do
      memory
      |> AgentMemory.add_message("assistant", %Normandy.Agents.ToolCallResponse{
        content: "round #{id}",
        tool_calls: [%Normandy.Components.ToolCall{id: id, name: "big", input: %{}}]
      })
      |> AgentMemory.add_message("tool", %Normandy.Components.ToolResult{
        tool_call_id: id,
        output: output
      })
    end

    # An earlier turn's iteration-cap notice follows a tool result too: a window starting
    # there is in an earlier turn and is kept as it was, never re-anchored on that turn's
    # task with rounds picked across the turn boundary.
    test ":oldest_first leaves a window that starts at an earlier turn's cap notice as it was" do
      memory =
        AgentMemory.new_memory(nil)
        |> AgentMemory.initialize_turn()
        |> AgentMemory.add_message("user", "T1 earlier task " <> String.duplicate("e", 2_000))
        |> one_round("a1", String.duplicate("x", 8_000))
        |> AgentMemory.add_message("user", "You have reached the tool-call limit")
        |> AgentMemory.add_message("assistant", "ANS1")
        |> AgentMemory.initialize_turn()
        |> AgentMemory.add_message("user", "T2 current task")
        |> one_round("a2", String.duplicate("x", 4_000))
        |> one_round("a3", String.duplicate("x", 2_000))

      before = AgentMemory.entry_chain(memory)

      assert {acc2, %{compacted: true}} =
               WMCompactor.maybe_compact(%{memory: memory}, %{model: "m", window: 200_000},
                 trigger_tokens: 3_400,
                 reserved_tokens: 0
               )

      # The cap notice, the earlier answer, and the whole current turn.
      assert Enum.map(AgentMemory.entry_chain(acc2.memory), & &1.id) ==
               before |> Enum.drop(3) |> Enum.map(& &1.id)

      WireCheck.assert_valid(request_messages(acc2.memory))
    end

    # An after_compact text stored right after the task (a compaction at turn start), and
    # an on_session_start text stored before it: both are user messages beside the task,
    # and the task stays with them.
    test ":oldest_first keeps the task when a hook's text is stored beside it" do
      for opening <- [
            ["TASK: why is the service down?", "INJECT: context restored"],
            ["SESSION START NOTES", "TASK: why is the service down?"]
          ] do
        memory =
          Enum.reduce(
            opening,
            AgentMemory.initialize_turn(AgentMemory.new_memory(nil)),
            &AgentMemory.add_message(&2, "user", &1)
          )

        memory =
          Enum.reduce(1..6, memory, &one_round(&2, "a#{&1}", String.duplicate("x", 4_000)))

        before = AgentMemory.entry_chain(memory)

        assert {acc2, %{compacted: true}} =
                 WMCompactor.maybe_compact(%{memory: memory}, %{model: "m", window: 200_000},
                   trigger_tokens: 6_000,
                   reserved_tokens: 0
                 )

        kept = AgentMemory.entry_chain(acc2.memory)
        assert Enum.map(Enum.take(kept, 2), & &1.id) == Enum.map(Enum.take(before, 2), & &1.id)
        # Then the newest whole rounds: older ones were dropped.
        rounds = Enum.drop(kept, 2)
        assert %{role: "assistant"} = hd(rounds)
        assert length(rounds) < length(before) - 2

        assert Enum.map(rounds, & &1.id) ==
                 before |> Enum.take(-length(rounds)) |> Enum.map(& &1.id)

        WireCheck.assert_valid(request_messages(acc2.memory))
      end
    end

    # A cap notice or after_compact texts inside the loop start the window there; the task
    # is still the one kept.
    test ":oldest_first keeps the task when the window starts at user messages inside the loop" do
      memory =
        AgentMemory.new_memory(nil)
        |> AgentMemory.initialize_turn()
        |> AgentMemory.add_message("user", "TASK")

      memory =
        Enum.reduce(1..3, memory, &one_round(&2, "b#{&1}", String.duplicate("x", 4_000)))
        |> AgentMemory.add_message("user", String.duplicate("I1 ", 1_500))
        |> AgentMemory.add_message("user", "I2 small")
        |> one_round("b4", String.duplicate("y", 2_000))
        |> one_round("b5", String.duplicate("y", 2_000))

      assert {acc2, %{compacted: true}} =
               WMCompactor.maybe_compact(%{memory: memory}, %{model: "m", window: 200_000},
                 trigger_tokens: 3_000,
                 reserved_tokens: 0
               )

      kept = AgentMemory.entry_chain(acc2.memory)
      assert %{role: "user", content: "TASK"} = hd(kept)
      WireCheck.assert_valid(request_messages(acc2.memory))
    end

    # A caller's own user messages in one turn (a document, then the question about it)
    # look like a task with a hook's text beside it. The caller message (DOC) is kept
    # whatever its size, so the question after it and the answer stay with it, rather
    # than a window that starts at the question; the answer is never paired with the
    # document alone.
    test ":oldest_first keeps a caller message over the low-water share with the question after it and its answer" do
      memory =
        AgentMemory.new_memory(nil)
        |> AgentMemory.add_message("user", "Q0 hi")
        |> AgentMemory.add_message("assistant", "A0 hello")
        |> AgentMemory.add_message("user", "DOC: " <> String.duplicate("d", 6_000))
        |> AgentMemory.add_message("user", "QUESTION: summarise the doc")
        |> AgentMemory.add_message("assistant", "ANSWER: summary")

      manager = Normandy.Context.WindowManager.new(max_tokens: 1_500, reserved_tokens: 0)

      {:ok, %{memory: kept}} =
        Normandy.Context.WindowManager.truncate_conversation(%{memory: memory}, manager)

      assert [{"user", "DOC: " <> _}, {"user", "QUESTION: summarise the doc"} | rest] =
               Enum.map(AgentMemory.entry_chain(kept), &{&1.role, &1.content})

      assert rest == [{"assistant", "ANSWER: summary"}]
    end

    # One turn answered T1, then went on with T2 (a question added to the answered turn,
    # as run(config, nil) leaves it). The window starts at T1's cap notice: it is kept as
    # it was, never T1 with T2's rounds.
    test ":oldest_first keeps a same-turn continuation's question with its rounds" do
      memory =
        AgentMemory.new_memory(nil)
        |> AgentMemory.add_message("user", "T1 earlier task " <> String.duplicate("e", 2_000))
        |> one_round("a1", String.duplicate("x", 8_000))
        |> AgentMemory.add_message("user", "You have reached the tool-call limit")
        |> AgentMemory.add_message("assistant", "ANS1")
        |> AgentMemory.add_message("user", "T2 current question")
        |> one_round("a2", String.duplicate("x", 4_000))
        |> one_round("a3", String.duplicate("x", 2_000))

      before = AgentMemory.entry_chain(memory)
      manager = Normandy.Context.WindowManager.new(max_tokens: 3_400, reserved_tokens: 0)

      {:ok, %{memory: kept}} =
        Normandy.Context.WindowManager.truncate_conversation(%{memory: memory}, manager)

      # The cap notice, ANS1, then T2 and both its rounds.
      assert Enum.map(AgentMemory.entry_chain(kept), & &1.id) ==
               before |> Enum.drop(3) |> Enum.map(& &1.id)

      WireCheck.assert_valid(request_messages(kept))
    end

    # Each compaction's after_compact text is carried forward and lands right after the
    # task, so later compactions find a pile of them there. The oldest go first; the task,
    # the newest text and the newest round stay.
    test ":oldest_first drops the oldest stacked texts after the task, keeping the task" do
      memory =
        AgentMemory.new_memory(nil)
        |> AgentMemory.add_message("user", "TASK: why did the service go down?")

      memory =
        Enum.reduce(1..4, memory, fn n, memory ->
          AgentMemory.add_message(
            memory,
            "user",
            "CONTEXT RESTORED #{n} " <> String.duplicate("c", 2_000)
          )
        end)

      memory =
        Enum.reduce(1..3, memory, &one_round(&2, "r#{&1}", String.duplicate("x", 4_000)))

      manager = Normandy.Context.WindowManager.new(max_tokens: 3_000, reserved_tokens: 0)

      {:ok, %{memory: compacted}} =
        Normandy.Context.WindowManager.truncate_conversation(%{memory: memory}, manager)

      before = AgentMemory.entry_chain(memory)
      kept = AgentMemory.entry_chain(compacted)

      # The task, the newest text, the newest round: as small as it gets with all three.
      assert Enum.map(kept, & &1.id) ==
               Enum.map([hd(before), Enum.at(before, 4) | Enum.take(before, -2)], & &1.id)

      assert Normandy.Context.WindowManager.estimate_conversation_tokens(compacted) <= 3_000
      WireCheck.assert_valid(request_messages(compacted))
    end

    # A task over the low-water share by itself, with an after_compact text after it: the
    # task stays, with the text and the newest round, rather than a window that starts at
    # the text.
    test ":oldest_first keeps a task over the low-water share when a text follows it" do
      memory =
        AgentMemory.new_memory(nil)
        |> AgentMemory.add_message("user", "TASK " <> String.duplicate("L", 8_000))
        |> AgentMemory.add_message("user", "CONTEXT RESTORED")

      memory =
        Enum.reduce(1..3, memory, &one_round(&2, "r#{&1}", String.duplicate("x", 4_000)))

      manager = Normandy.Context.WindowManager.new(max_tokens: 3_000, reserved_tokens: 0)

      {:ok, %{memory: compacted}} =
        Normandy.Context.WindowManager.truncate_conversation(%{memory: memory}, manager)

      before = AgentMemory.entry_chain(memory)
      kept = AgentMemory.entry_chain(compacted)

      assert Enum.map(kept, & &1.id) ==
               Enum.map(Enum.take(before, 2) ++ Enum.take(before, -2), & &1.id)

      WireCheck.assert_valid(request_messages(compacted))
    end

    # A caller that adds a question by hand to the same, unfinished turn: right after a
    # tool result, or right after a paused response. A cut past it carries it forward:
    # kept, in order, right before the rounds kept after it.
    test ":oldest_first keeps a follow-up question added after a tool result or a paused response" do
      paused = %Normandy.Agents.ToolCallResponse{
        content: "",
        stop_reason: :pause_turn,
        content_blocks: [
          %{"type" => "server_tool_use", "id" => "sx", "name" => "web_search", "input" => %{}}
        ]
      }

      big = String.duplicate("x", 4_000)

      task =
        AgentMemory.add_message(
          AgentMemory.new_memory(nil),
          "user",
          "T1 " <> String.duplicate("e", 2_000)
        )

      after_result =
        task
        |> one_round("a1", big)
        |> one_round("a2", big)
        |> AgentMemory.add_message("user", "Q2 follow-up question")
        |> one_round("a3", big)
        |> one_round("a4", big)
        |> one_round("a5", big)

      after_pause =
        task
        |> one_round("p0", big)
        |> AgentMemory.add_message("assistant", paused)
        |> AgentMemory.add_message("user", "Q2 after pause")
        |> one_round("b1", big)
        |> one_round("b2", big)
        |> one_round("b3", big)

      manager = Normandy.Context.WindowManager.new(max_tokens: 3_000, reserved_tokens: 0)

      for memory <- [after_result, after_pause] do
        before = AgentMemory.entry_chain(memory)

        question =
          Enum.find(before, &(&1.role == "user" and String.starts_with?(&1.content, "Q2")))

        {:ok, %{memory: compacted}} =
          Normandy.Context.WindowManager.truncate_conversation(%{memory: memory}, manager)

        kept = AgentMemory.entry_chain(compacted)
        assert length(kept) < length(before)

        # An ordered subsequence that keeps the task, the question, the newest round, and
        # an assistant message right after the question.
        kept_ids = Enum.map(kept, & &1.id)
        assert Enum.filter(Enum.map(before, & &1.id), &(&1 in kept_ids)) == kept_ids
        assert hd(kept).id == hd(before).id
        assert Enum.map(Enum.take(kept, -2), & &1.id) == Enum.map(Enum.take(before, -2), & &1.id)
        index = Enum.find_index(kept, &(&1.id == question.id))
        assert %{role: "assistant"} = Enum.at(kept, index + 1)

        WireCheck.assert_valid(request_messages(compacted))
      end
    end

    test ":trigger_tokens compacts below the window and never above it" do
      acc = history_acc(16)
      before = Normandy.Context.WindowManager.estimate_conversation_tokens(acc.memory)
      ctx = %{model: "m", window: 200_000}

      assert {_, %{compacted: false}} = WMCompactor.maybe_compact(acc, ctx, [])

      assert {_, %{compacted: true} = meta} =
               WMCompactor.maybe_compact(acc, ctx, trigger_tokens: div(before, 2))

      assert meta.tokens_after <= div(before, 2)

      # A cap above the window less the reserve changes nothing.
      small = %{model: "m", window: before + 100}

      assert {_, %{compacted: false}} =
               WMCompactor.maybe_compact(acc, small, trigger_tokens: 10_000_000)
    end

    test "a :low_water outside (0.0, 1.0] raises when the options are checked" do
      for bad <- [0.0, 1.5, 1, -0.1] do
        assert_raise ArgumentError, ~r/low_water/, fn ->
          WMCompactor.validate_opts!([low_water: bad], {MyAgent, :new, 1})
        end
      end

      assert [low_water: 0.25] =
               Keyword.take(WMCompactor.validate_opts!([low_water: 0.25], {MyAgent, :new, 1}), [
                 :low_water
               ])
    end

    test "conversation over the window is truncated (oldest_first default)" do
      # ~25 chars each → ~6 tokens/msg + 10 overhead; 40 messages well exceeds a
      # tiny 80-token window minus 64 reserved.
      msgs = for i <- 1..40, do: {"user", "message number #{i} padding"}
      acc = %{memory: mem_with(msgs)}

      {result, meta} =
        WMCompactor.maybe_compact(acc, %{model: "m", window: 80}, reserved_tokens: 16)

      assert meta.compacted == true
      assert meta.tokens_after < meta.tokens_before
      assert length(AgentMemory.history(result.memory)) < length(AgentMemory.history(acc.memory))
      assert meta.strategy == :oldest_first
    end

    test ":summarize strategy returns error meta when client returns unexpected response shape" do
      # The client returns a struct with no :chat_message key.
      # Summarizer.call_llm_for_summary/5 pattern-matches only %{chat_message: binary};
      # anything else falls to the `other ->` clause → {:error, {:unexpected_response, _}}.
      # That propagates through compress_conversation → ensure_within_limit as {:error, _},
      # hitting the error branch in Compactor.WindowManager.run/2:
      #   {:error, reason} -> {acc, %{compacted: false, error: reason}}
      client = %StubClient{reply: fn _ -> %Normandy.Agents.ToolCallResponse{} end}

      # 10 messages with enough content so estimate_conversation_tokens exceeds the
      # tiny window (window: 80, reserved_tokens: 64 → target = 16 tokens), forcing
      # truncate_with_summary to run. With target=16, div(16,2)=8, so keep_recent=max(0,5)=5,
      # and 10 > 5 ensures do_compress_conversation's summarize branch fires.
      msgs = for i <- 1..10, do: {"user", "message number #{i} in this test conversation padding"}
      acc = %{memory: mem_with(msgs), client: client, model: "m"}

      original_history = AgentMemory.history(acc.memory)

      {returned_acc, meta} =
        WMCompactor.maybe_compact(acc, %{model: "m", window: 80},
          strategy: :summarize,
          reserved_tokens: 64
        )

      # Error branch fired: compacted must be false and :error key must be present.
      assert meta.compacted == false

      assert Map.has_key?(meta, :error),
             "expected :error key in meta (error branch not reached), got: #{inspect(meta)}"

      # Reason must be the unexpected-response tuple, not swallowed or replaced.
      assert {:unexpected_response, %{}} = meta.error

      # The original acc is returned unchanged — no partially-mutated memory.
      assert AgentMemory.history(returned_acc.memory) == original_history
    end

    # Since Normandy.LLM.Call checks the response shape (6280534), a client answering
    # %Response{content: nil} is a wrong return: compaction raises Call's named
    # ArgumentError instead of returning {:error, {:unexpected_response, nil}}.
    test ":summarize raises Call's ArgumentError when the client answers content: nil" do
      msgs = for i <- 1..10, do: {"user", "message number #{i} in this test conversation padding"}

      acc = %{
        memory: mem_with(msgs),
        client: %StubClient{reply: fn _ -> {:ok, %Normandy.LLM.Response{content: nil}} end},
        model: "m"
      }

      assert_raise ArgumentError,
                   ~r/must return \{:ok, %Normandy.LLM.Response\{\}\}.*content: nil/,
                   fn ->
                     WMCompactor.maybe_compact(acc, %{model: "m", window: 80},
                       strategy: :summarize,
                       reserved_tokens: 64
                     )
                   end
    end

    test ":summarize keeps history when the summarization call fails" do
      msgs = for i <- 1..10, do: {"user", "message number #{i} in this test conversation padding"}

      acc = %{
        memory: mem_with(msgs),
        client: %StubClient{
          reply: fn _ ->
            {:error, Normandy.LLMError.new(type: :overloaded, status: 529, retryable?: true)}
          end
        },
        model: "m"
      }

      original_history = AgentMemory.history(acc.memory)

      {returned_acc, meta} =
        WMCompactor.maybe_compact(acc, %{model: "m", window: 80},
          strategy: :summarize,
          reserved_tokens: 64
        )

      assert meta.compacted == false
      assert %Normandy.LLMError{type: :overloaded} = meta.error
      assert AgentMemory.history(returned_acc.memory) == original_history
    end

    test ":summarize keeps history when the summary comes back empty" do
      msgs = for i <- 1..10, do: {"user", "message number #{i} in this test conversation padding"}

      acc = %{
        memory: mem_with(msgs),
        client: %StubClient{reply: &%{&1 | chat_message: ""}},
        model: "m"
      }

      original_history = AgentMemory.history(acc.memory)

      {returned_acc, meta} =
        WMCompactor.maybe_compact(acc, %{model: "m", window: 80},
          strategy: :summarize,
          reserved_tokens: 64
        )

      assert meta.compacted == false
      assert meta.error == :empty_summary
      assert AgentMemory.history(returned_acc.memory) == original_history
    end

    defp two_turns(old_msgs, new_msgs) do
      old =
        Enum.reduce(
          old_msgs,
          AgentMemory.initialize_turn(AgentMemory.new_memory(nil)),
          fn {r, c}, m -> AgentMemory.add_message(m, r, c) end
        )

      Enum.reduce(new_msgs, AgentMemory.initialize_turn(old), fn {r, c}, m ->
        AgentMemory.add_message(m, r, c)
      end)
    end

    defp estimate(history_msgs) do
      Enum.sum(
        for m <- history_msgs,
            do: Normandy.Context.WindowManager.estimate_message_content_tokens(m.content) + 10
      )
    end

    test "compacting only earlier turns' history reports tokens_removed: 0" do
      old = for i <- 1..6, do: {"user", "earlier turn message #{i} with padding text"}
      acc = %{memory: two_turns(old, [{"user", "q"}, {"assistant", "a"}])}

      {_acc2, meta} =
        WMCompactor.maybe_compact(acc, %{model: "m", window: 80}, reserved_tokens: 16)

      assert meta.compacted
      assert meta.tokens_before > meta.tokens_after
      assert meta.tokens_removed == 0
    end

    test "removing this turn's messages reports their estimate (equals the net drop without a summary)" do
      msgs = for i <- 1..10, do: {"user", "this turn message #{i} with padding text"}
      acc = %{memory: two_turns([], msgs)}

      {acc2, meta} =
        WMCompactor.maybe_compact(acc, %{model: "m", window: 80}, reserved_tokens: 16)

      kept = length(AgentMemory.history(acc2.memory))
      removed = Enum.take(AgentMemory.history(acc.memory), 10 - kept)

      assert meta.tokens_removed > 0
      assert meta.tokens_removed == estimate(removed)
      assert meta.tokens_removed == meta.tokens_before - meta.tokens_after
    end

    test ":summarize counts the removed messages, never the summary (gross > net)" do
      msgs = for i <- 1..10, do: {"user", "message number #{i} in this test conversation padding"}

      acc = %{
        memory: two_turns([], msgs),
        client: %Normandy.Test.MockSummarizerClient{summary_response: "a short summary"},
        model: "m"
      }

      {acc2, meta} =
        WMCompactor.maybe_compact(acc, %{model: "m", window: 80},
          reserved_tokens: 64,
          strategy: :summarize
        )

      # summary + kept suffix
      kept = length(AgentMemory.history(acc2.memory)) - 1
      removed = Enum.take(AgentMemory.history(acc.memory), 10 - kept)

      assert meta.compacted
      assert meta.tokens_removed == estimate(removed)
      assert meta.tokens_removed > meta.tokens_before - meta.tokens_after
    end
  end
end
