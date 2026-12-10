defmodule Normandy.Test.WireCheck do
  @moduledoc """
  Checks that request messages (`%Normandy.Components.Message{}`, as
  `AgentMemory.request_messages/1` builds them or `FakeClient.requests/1` records them)
  are a conversation the Messages API accepts: the first message is a user message
  (`"user"` or `"tool"`, which goes out as one), every `tool_use` block has its
  `tool_result` in the next message, and no `tool_result` answers a `tool_use` that is
  not in the message before it.
  """

  import ExUnit.Assertions

  @doc "Asserts `messages` are wire-valid; returns `:ok`."
  def assert_valid([first | _] = messages) do
    refute first.role == "assistant",
           "the conversation starts with an assistant message: #{inspect(first, limit: 5)}"

    messages
    |> Enum.chunk_every(2, 1)
    |> Enum.each(fn
      [previous, next] -> check_pair(previous, next)
      [_last] -> :ok
    end)

    assert ids(first, "tool_result", :tool_use_id) == [],
           "the first message answers a tool_use that is not in the request"

    :ok
  end

  def assert_valid([]), do: flunk("the request has no messages")

  defp check_pair(previous, next) do
    uses = if previous.role == "assistant", do: ids(previous, "tool_use", :id), else: []
    results = if next.role == "assistant", do: [], else: ids(next, "tool_result", :tool_use_id)

    assert Enum.sort(uses) -- results == [],
           "tool_use #{inspect(Enum.sort(uses) -- results)} has no tool_result in the next message"

    assert results -- uses == [],
           "tool_result #{inspect(results -- uses)} answers no tool_use of the message before it"
  end

  defp ids(%{content: blocks}, type, key) when is_list(blocks) do
    for block <- blocks, is_map(block), field(block, :type) == type, do: field(block, key)
  end

  defp ids(_message, _type, _key), do: []

  defp field(block, key), do: Map.get(block, key) || Map.get(block, Atom.to_string(key))
end
