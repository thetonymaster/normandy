defmodule Normandy.Context.WindowManagerPropertyTest do
  @moduledoc """
  `:oldest_first` over generated conversations: several turns, tool rounds with 1-3 calls,
  paused server-tool chains, hook texts (at a turn's start, stacked large after its task,
  and inside its loop),
  iteration-cap notices, same-turn continuations (a new question in the turn that
  answered the last one, as `BaseAgent.run(config, nil)` leaves it), follow-up questions
  added by hand after a tool result, a cap notice or a paused response, and memories with
  `max_messages`.

  Whatever it keeps is a conversation the API accepts; every user message the window
  `AgentMemory.keep_count/2` picks (the rule before tool rounds were cut) keeps is kept, the
  newest caller message (a user message that starts its turn or follows a final answer)
  among them, and that message, whatever its size, whenever a round or an answer follows
  it; a kept user message keeps the final answer that answered it; and a kept final
  answer keeps the user message right before it in its turn.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Normandy.Agents.ToolCallResponse
  alias Normandy.Components.{AgentMemory, ToolCall, ToolResult}
  alias Normandy.Context.WindowManager
  alias Normandy.Test.WireCheck

  defp round_gen do
    fixed_map(%{
      kind: member_of([:plain, :plain, :plain, :paused]),
      calls: integer(1..3),
      size: member_of([10, 200, 1_000, 4_000]),
      texts_after: member_of([0, 0, 0, 1, 2]),
      follow_up: member_of([nil, nil, nil, nil, :after_result, :after_cap, :after_pause])
    })
  end

  defp turn_gen do
    fixed_map(%{
      continues: member_of([false, false, false, true]),
      doc: member_of([false, false, false, true]),
      task: member_of([5, 100, 2_000, 8_000, 30_000]),
      text_at_start: member_of([false, false, true]),
      stacked: member_of([0, 0, 0, 2, 4]),
      rounds: list_of(round_gen(), max_length: 5),
      ending: member_of([:answer, :answer, :cap_then_answer, :open])
    })
  end

  defp str(n), do: String.duplicate("x", n)

  defp build(turns, max_messages) do
    turns
    |> Enum.with_index()
    |> Enum.reduce(AgentMemory.new_memory(max_messages), fn {turn, t}, m ->
      m = if turn.continues and t > 0, do: m, else: AgentMemory.initialize_turn(m)
      m = if turn.doc, do: user(m, "DOC#{t} " <> str(4_000)), else: m
      m = user(m, "TASK#{t} " <> str(turn.task))
      m = if turn.text_at_start, do: user(m, "INJ-start#{t}"), else: m
      # After_compact texts of about 500 tokens each, stacked after the task as earlier
      # compactions leave them.
      m = Enum.reduce(1..turn.stacked//1, m, &user(&2, "INJ-stack#{t}.#{&1} " <> str(2_000)))

      m =
        turn.rounds
        |> Enum.with_index()
        |> Enum.reduce(m, fn {round, r}, m ->
          m = add_round(m, "t#{t}r#{r}", round)
          m = Enum.reduce(1..round.texts_after//1, m, &user(&2, "INJ#{t}.#{r}.#{&1}"))
          follow_up(m, "Q#{t}.#{r}", round.follow_up)
        end)

      case turn.ending do
        :answer -> answer(m, "ANSWER#{t}")
        :cap_then_answer -> m |> user("CAP") |> answer("ANSWER#{t}")
        :open -> m
      end
    end)
  end

  # A question a caller adds by hand to the same, unfinished turn.
  defp follow_up(m, _text, nil), do: m
  defp follow_up(m, text, :after_result), do: user(m, text)
  defp follow_up(m, text, :after_cap), do: m |> user("CAP") |> user(text)

  defp follow_up(m, text, :after_pause) do
    use = %{
      "type" => "server_tool_use",
      "id" => "srv_#{text}",
      "name" => "web_search",
      "input" => %{}
    }

    m
    |> AgentMemory.add_message("assistant", %ToolCallResponse{
      content: "",
      stop_reason: :pause_turn,
      content_blocks: [use]
    })
    |> user(text)
  end

  defp user(m, text), do: AgentMemory.add_message(m, "user", text)
  defp answer(m, text), do: AgentMemory.add_message(m, "assistant", text)

  defp add_round(m, tag, %{kind: :plain} = round) do
    calls = for j <- 1..round.calls, do: %ToolCall{id: "#{tag}_#{j}", name: "big", input: %{}}

    m
    |> AgentMemory.add_message("assistant", %ToolCallResponse{content: tag, tool_calls: calls})
    |> results(calls, round.size)
  end

  # A paused server-tool response, then its continuation that answers the server tool
  # use and calls a client tool.
  defp add_round(m, tag, %{kind: :paused} = round) do
    use = %{
      "type" => "server_tool_use",
      "id" => "srv_#{tag}",
      "name" => "web_search",
      "input" => %{}
    }

    result = %{
      "type" => "web_search_tool_result",
      "tool_use_id" => "srv_#{tag}",
      "content" => [%{"type" => "web_search_result", "url" => "u", "title" => str(round.size)}]
    }

    call = %ToolCall{id: "#{tag}_c", name: "big", input: %{}}

    tool_use = %{"type" => "tool_use", "id" => call.id, "name" => "big", "input" => %{}}

    m
    |> AgentMemory.add_message("assistant", %ToolCallResponse{
      content: "",
      stop_reason: :pause_turn,
      content_blocks: [%{"type" => "text", "text" => "searching"}, use]
    })
    |> AgentMemory.add_message("assistant", %ToolCallResponse{
      content: "found",
      tool_calls: [call],
      stop_reason: :tool_use,
      content_blocks: [result, %{"type" => "text", "text" => "found"}, tool_use]
    })
    |> results([call], round.size)
  end

  defp results(m, calls, size) do
    Enum.reduce(calls, m, fn call, m ->
      AgentMemory.add_message(m, "tool", %ToolResult{tool_call_id: call.id, output: str(size)})
    end)
  end

  # What keep_count/2 keeps at the low-water share (the rule before tool rounds were cut).
  defp keep_count_window(entries, target) do
    fitting =
      entries
      |> Enum.reverse()
      |> Enum.reduce_while({0, 0}, fn e, {count, tokens} ->
        tokens = tokens + AgentMemory.entry_tokens(e)
        if tokens <= target, do: {:cont, {count + 1, tokens}}, else: {:halt, {count, tokens}}
      end)
      |> elem(0)

    keep =
      entries |> Enum.reverse() |> Enum.map(& &1.role) |> AgentMemory.keep_count(max(fitting, 1))

    Enum.take(entries, -keep)
  end

  defp newest_caller_message(entries) do
    [nil | entries]
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.reduce(nil, fn
      [before, %{role: "user"} = entry], acc ->
        if caller_message?(before, entry), do: entry, else: acc

      _pair, acc ->
        acc
    end)
  end

  defp caller_message?(nil, _entry), do: true
  defp caller_message?(%{turn_id: a}, %{turn_id: b}) when a != b, do: true
  defp caller_message?(%{role: "assistant", content: content}, _entry), do: is_binary(content)
  defp caller_message?(_before, _entry), do: false

  # The final answer to the user message `user`: the first assistant message after it that
  # neither calls a tool nor pauses, before the next caller message; nil when none.
  defp answer_to(entries, user) do
    entries
    |> Enum.drop_while(&(&1.id != user.id))
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.reduce_while(nil, fn
      [_before, %{role: "assistant", content: content} = entry], nil when is_binary(content) ->
        {:halt, entry}

      [before, %{role: "user"} = entry], nil ->
        if caller_message?(before, entry), do: {:halt, nil}, else: {:cont, nil}

      _pair, nil ->
        {:cont, nil}
    end)
  end

  property "oldest_first keeps a wire-valid conversation, the user messages the old window kept, and their answers" do
    check all(
            turns <- list_of(turn_gen(), min_length: 1, max_length: 3),
            max_messages <- member_of([nil, nil, nil, 6, 12]),
            share <- member_of([4, 2, 1]),
            fixed <- member_of([nil, 800, 3_000]),
            max_runs: 2_000
          ) do
      memory = build(turns, max_messages)
      entries = AgentMemory.entry_chain(memory)
      total = WindowManager.estimate_conversation_tokens(memory)
      max_tokens = max(fixed || if(share == 1, do: total - 1, else: div(total, share)), 2)

      manager = WindowManager.new(max_tokens: max_tokens, reserved_tokens: 0)

      {:ok, %{memory: compacted}} =
        WindowManager.truncate_conversation(%{memory: memory}, manager)

      kept = AgentMemory.entry_chain(compacted)
      kept_ids = MapSet.new(kept, & &1.id)

      WireCheck.assert_valid(compacted |> AgentMemory.history() |> AgentMemory.request_messages())

      # Kept entries are entries of the memory, in their order.
      assert Enum.filter(Enum.map(entries, & &1.id), &MapSet.member?(kept_ids, &1)) ==
               Enum.map(kept, & &1.id)

      if total > max_tokens do
        # What the old rule leaves, through the same keep_entries (and max_messages cap).
        old =
          memory
          |> AgentMemory.keep_entries(keep_count_window(entries, floor(max_tokens * 0.5)))
          |> AgentMemory.entry_chain()

        for %{role: "user"} = entry <- old do
          assert MapSet.member?(kept_ids, entry.id),
                 "dropped #{inspect(String.slice(entry.content, 0, 12))}, which the old window kept"
        end

        caller = newest_caller_message(entries)

        if caller && Enum.any?(old, &(&1.id == caller.id)) do
          assert MapSet.member?(kept_ids, caller.id)
        end

        # And whatever the old window did: the caller message is kept once a round or an
        # answer follows it, however large it is and however many texts are stacked after it.
        if caller && is_nil(max_messages) &&
             Enum.any?(Enum.drop_while(entries, &(&1.id != caller.id)), &(&1.role == "assistant")) do
          assert MapSet.member?(kept_ids, caller.id),
                 "dropped the caller message #{inspect(String.slice(caller.content, 0, 12))}"
        end
      end

      for %{role: "user"} = entry <- kept, answer = answer_to(entries, entry), answer != nil do
        assert MapSet.member?(kept_ids, answer.id),
               "kept #{inspect(String.slice(entry.content, 0, 12))} without its answer " <>
                 inspect(String.slice(answer.content, 0, 12))
      end

      # And the other way: a kept final answer keeps the user message right before it in
      # its turn (the message it answers, or the cap notice that asked for it).
      for {%{role: "assistant", content: content} = answer, i} <- Enum.with_index(entries),
          is_binary(content),
          MapSet.member?(kept_ids, answer.id),
          question = entries |> Enum.take(i) |> Enum.reverse() |> Enum.find(&(&1.role == "user")),
          question != nil and question.turn_id == answer.turn_id do
        assert MapSet.member?(kept_ids, question.id),
               "kept #{inspect(String.slice(content, 0, 12))} without " <>
                 inspect(String.slice(question.content, 0, 12))
      end
    end
  end
end
