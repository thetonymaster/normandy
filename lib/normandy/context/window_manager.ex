defmodule Normandy.Context.WindowManager do
  @moduledoc """
  Manages context window limits for conversations with automatic truncation strategies.

  Provides utilities for tracking token usage, managing context window limits,
  and automatically truncating conversation history when approaching limits.

  ## Features

  - Token counting for messages and conversations
  - Context window passed in by the caller (no built-in model table)
  - Multiple truncation strategies (oldest-first, sliding window, summarization)
  - Automatic context management with AgentMemory integration

  ## Example

      # Create a window manager with the model's context window
      manager = WindowManager.new(max_tokens: 200_000)

      # Check if we're within limits
      {:ok, within_limit?} = WindowManager.within_limit?(manager, agent)

      # Automatically truncate if needed
      case WindowManager.ensure_within_limit(agent, manager) do
        {:ok, updated_agent} -> updated_agent
        {:error, reason} -> handle_summary_failure(agent, reason)
      end

  ## Truncation Strategies

  - `:oldest_first` - Remove oldest messages first (default)
  - `:summarize` - Summarize old messages before removing; needs the agent's
    `:client` (a `%BaseAgentConfig{}` always has one) and raises `ArgumentError`
    without it

  The kept messages always start at a user message, so the conversation stays
  valid for the API (no leading assistant turn, no tool result without its
  tool use). `:oldest_first` drops whole earlier turns first.

  Inside the newest turn it keeps the caller's message and cuts the tool loop
  after it. The caller's message is the newest user message of that turn that
  starts the turn or follows a final answer (an assistant message that neither
  calls a tool nor pauses). A user message after a tool result, after a paused
  response or after another user message (the iteration-cap notice, an
  `after_compact` text, a question added by hand to an unfinished turn) never
  is. In `Normandy.Agents.Turn.Server` an `on_session_start` text is stored
  before the turn begins, in a turn of its own, so the task is the caller's
  message alone; only in a memory built by hand with such a text first in the
  task's turn is that text the caller's message, with the task right after it
  joining it.

  When the window would start at the caller's message but does not fit (a
  turn's tool results are `"tool"` messages, so its task is often its only user
  message), or would start at a user message after it, the caller's message is
  kept with the user messages right after it, and whole older tool rounds after
  them are dropped (an assistant message with its tool uses and every result
  that answers them) until the newest rounds fit beside them. A user message of
  the turn the cut passes (a follow-up question, an `after_compact` text, the
  cap notice) is carried forward: it is kept, in its order, right before the
  rounds kept after it, and it counts against the low-water share like the
  caller's message. Carried messages sit right after the caller's message, so
  the next compaction finds them among the user messages right after it: small
  `after_compact` texts pile up there, one per compaction. When those messages,
  the caller's message and the newest round together are over the low-water
  share, the oldest of them are dropped until they fit; the newest of them
  stays, and so does any the window below would keep. The caller's message is
  kept whatever its size, and if even the newest round does not fit, it is kept
  rather than an empty history, so a compaction can leave more than the
  low-water share. When what it leaves plus the next round is over the trigger
  (a task over the low-water share, or a single `after_compact` text near a third
  of the trigger), every request compacts, and each compaction strips thinking
  and changes the prompt's cached prefix. A caller's message that takes most of
  the context window can leave a request over the window: it fails with the
  context-window error rather than continuing without the task.

  Otherwise the window starts as before: at the oldest user message among the
  newest messages that fit, or else at the newest one. That covers a window
  starting before the caller's message, which keeps it, and no round or answer
  after the caller's message and the user messages right after it yet, where
  the task can still be lost behind a text stored after it.

  `:summarize` keeps everything from the user message that starts the window
  (`:keep_recent`'s rule in `Normandy.Context.Summarizer`) and summarizes what
  comes before it. In a single turn's tool loop whose only user message is the
  task, that is the whole turn: it has nothing to summarize and leaves the
  history as it is. When the loop holds a later user message (an `after_compact`
  text, the cap notice), the window can start there, and the task and the
  rounds before it are summarized.
  """

  alias Normandy.Agents.ToolCallResponse
  alias Normandy.Components.AgentMemory
  alias Normandy.Context.Summarizer
  alias Normandy.Context.TokenEstimate
  alias Normandy.Options

  @type strategy :: :oldest_first | :summarize
  @type t :: %__MODULE__{
          max_tokens: pos_integer(),
          reserved_tokens: non_neg_integer(),
          strategy: strategy(),
          summary_max_tokens: pos_integer() | nil,
          low_water: float()
        }

  defstruct max_tokens: nil,
            reserved_tokens: 4096,
            strategy: :oldest_first,
            summary_max_tokens: nil,
            low_water: 0.5

  @new_opts_schema NimbleOptions.new!(
                     max_tokens: [
                       type: :pos_integer,
                       doc:
                         "**Required.** The model's context window in tokens. Inside an agent the " <>
                           "compactor passes the window resolved through the configured " <>
                           "`Normandy.Behaviours.ModelCatalog`; standalone, take it from " <>
                           "`Claudio.Models.get/2` (`\"max_input_tokens\"`)."
                     ],
                     reserved_tokens: [
                       type: :non_neg_integer,
                       default: 4096,
                       doc: "Tokens kept free for the response."
                     ],
                     strategy: [
                       type: {:in, [:oldest_first, :summarize]},
                       default: :oldest_first,
                       doc: "The truncation strategy."
                     ],
                     summary_max_tokens: [
                       type: {:or, [:pos_integer, nil]},
                       default: nil,
                       doc:
                         "`max_tokens` of the `:summarize` strategy's summary call; `nil` is " <>
                           "`Normandy.Context.Summarizer`'s default (the agent's `max_tokens`, " <>
                           "else 16_000)."
                     ],
                     low_water: [
                       type: {:custom, __MODULE__, :check_low_water, []},
                       default: 0.5,
                       doc:
                         "The share of the limit a compaction cuts the history to (`0.0 < x <= " <>
                           "1.0`): `:oldest_first` keeps the newest messages that fit in it, " <>
                           "`:summarize` keeps that much beside the summary. Below `1.0` the " <>
                           "next rounds fit again, so a long tool loop compacts once per cycle, " <>
                           "not at every boundary."
                     ]
                   )

  @doc false
  def check_low_water(x) when is_float(x) and x > 0.0 and x <= 1.0, do: {:ok, x}

  def check_low_water(x),
    do: {:error, "expected a float greater than 0.0 and at most 1.0, got: #{inspect(x)}"}

  @doc false
  # The compactor (Behaviours.Compactor.WindowManager) takes :strategy's type from here.
  def __opts_schema__(:new), do: @new_opts_schema

  @doc """
  Creates a new WindowManager.

  ## Options

  #{Options.docs(@new_opts_schema)}

  ## Example

      manager = WindowManager.new(max_tokens: 200_000, strategy: :oldest_first)
  """
  @spec new(keyword() | map()) :: t()
  def new(opts \\ []) do
    opts = Options.validate!(opts, @new_opts_schema, {__MODULE__, :new, 1})

    unless Keyword.has_key?(opts, :max_tokens) do
      raise ArgumentError,
            "Normandy.Context.WindowManager.new/1: requires :max_tokens (the model's context " <>
              "window in tokens); Normandy no longer ships a static model table. Use the " <>
              "agent's resolved window or Claudio.Models.get/2 \"max_input_tokens\"."
    end

    %__MODULE__{
      max_tokens: Keyword.fetch!(opts, :max_tokens),
      reserved_tokens: Keyword.fetch!(opts, :reserved_tokens),
      strategy: Keyword.fetch!(opts, :strategy),
      summary_max_tokens: Keyword.fetch!(opts, :summary_max_tokens),
      low_water: Keyword.fetch!(opts, :low_water)
    }
  end

  @doc """
  Estimates token count for a message.

  This is a rough estimate based on character count.
  For accurate counts, use `Normandy.Context.TokenCounter.count_message/3`.

  ## Example

      tokens = WindowManager.estimate_tokens("Hello, world!")
      #=> ~4 tokens
  """
  @spec estimate_tokens(String.t()) :: non_neg_integer()
  defdelegate estimate_tokens(text), to: TokenEstimate

  @doc """
  Estimates total tokens in conversation history.

  ## Example

      tokens = WindowManager.estimate_conversation_tokens(agent.memory)
  """
  @spec estimate_conversation_tokens(AgentMemory.t()) :: non_neg_integer()
  def estimate_conversation_tokens(memory) do
    # Each message's estimate (its content plus ~10 tokens for role and structure) is
    # computed when the message is stored (AgentMemory.Entry's `tokens`).
    memory
    |> AgentMemory.entry_chain()
    |> Enum.reduce(0, fn entry, acc -> acc + AgentMemory.entry_tokens(entry) end)
  end

  @doc """
  Estimates token count for message content.

  ## Example

      tokens = WindowManager.estimate_message_content_tokens("Hello")
      #=> ~2
  """
  @spec estimate_message_content_tokens(term()) :: non_neg_integer()
  defdelegate estimate_message_content_tokens(content), to: TokenEstimate

  @doc """
  Checks if current conversation is within token limit.

  ## Example

      case WindowManager.within_limit?(manager, agent) do
        {:ok, true} -> :continue
        {:ok, false} -> :truncate_needed
      end
  """
  @spec within_limit?(t(), struct()) :: {:ok, boolean()}
  def within_limit?(%__MODULE__{} = manager, agent) do
    current_tokens = estimate_conversation_tokens(agent.memory)
    available_tokens = manager.max_tokens - manager.reserved_tokens

    {:ok, current_tokens <= available_tokens}
  end

  @doc """
  Ensures agent's conversation stays within context window limit.

  Automatically truncates history if needed using the configured strategy.
  Returns `{:error, reason}` when the `:summarize` strategy's summarization
  fails, leaving the agent unchanged.

  ## Example

      {:ok, updated_agent} = WindowManager.ensure_within_limit(agent, manager)
  """
  @spec ensure_within_limit(struct(), t()) :: {:ok, struct()} | {:error, term()}
  def ensure_within_limit(agent, %__MODULE__{} = manager) do
    case within_limit?(manager, agent) do
      {:ok, true} ->
        {:ok, agent}

      {:ok, false} ->
        truncate_conversation(agent, manager)
    end
  end

  @doc """
  Truncates conversation history using the configured strategy.

  Returns `{:error, reason}` when the `:summarize` strategy's summarization
  fails, leaving the agent unchanged.

  ## Example

      case WindowManager.truncate_conversation(agent, manager) do
        {:ok, updated_agent} -> updated_agent
        {:error, reason} -> handle_summary_failure(agent, reason)
      end
  """
  @spec truncate_conversation(struct(), t()) :: {:ok, struct()} | {:error, term()}
  def truncate_conversation(agent, %__MODULE__{strategy: strategy} = manager) do
    case strategy do
      :oldest_first ->
        truncate_oldest_first(agent, manager)

      :summarize ->
        truncate_with_summary(agent, manager)
    end
  end

  # Private truncation strategies

  defp truncate_oldest_first(agent, manager) do
    target_tokens = manager.max_tokens - manager.reserved_tokens
    current_tokens = estimate_conversation_tokens(agent.memory)

    if current_tokens <= target_tokens do
      {:ok, agent}
    else
      # Remove oldest messages until under limit, reading each message's cached
      # estimate (AgentMemory.Entry's `tokens`).
      entries = AgentMemory.entry_chain(agent.memory)
      target = low_water(manager)
      fitting = max(newest_fitting(entries, target), 1)

      # Start the kept window at a user message (see AgentMemory.keep_count/2). The kept
      # part is cut to the low-water share of the target, so the next rounds fit before
      # the next compaction.
      keep =
        entries
        |> Enum.reverse()
        |> Enum.map(& &1.role)
        |> AgentMemory.keep_count(fitting)

      start = length(entries) - keep
      anchor = caller_message(entries)

      # The window keep_count/2 chose is kept when it already starts before the newest
      # turn's newest caller message (`anchor`), or starts at it and fits. One that had to
      # reach back past the newest messages that fit (a turn's tool loop stores its results
      # as "tool" messages, so its task is often the only user message), or that starts at
      # a user message inside the loop, keeps the caller message and its newest rounds.
      kept =
        if is_nil(anchor) or start < anchor or (start == anchor and keep <= fitting),
          do: Enum.drop(entries, start),
          else: keep_task_and_rounds(entries, anchor, start, target)

      # Each kept message stays under its entry id (a compactor reports what it dropped
      # by entry id) and turn, with its stored content.
      {:ok, %{agent | memory: AgentMemory.keep_entries(agent.memory, kept)}}
    end
  end

  # The index of the newest turn's newest caller message, or nil: a user message that
  # starts its turn or follows a final answer (an assistant message that neither calls a
  # tool nor pauses). A user message after a tool result, a paused response or another
  # user message (the iteration-cap notice, an after_compact text) is never one; an
  # on_session_start text stored first in its turn is.
  defp caller_message(entries) do
    turn_id = List.last(entries).turn_id

    [nil | entries]
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.with_index()
    |> Enum.reduce(nil, fn
      {[before, %{role: "user", turn_id: ^turn_id}], i}, acc ->
        if opens_exchange?(before, turn_id), do: i, else: acc

      _pair, acc ->
        acc
    end)
  end

  defp opens_exchange?(nil, _turn_id), do: true
  defp opens_exchange?(%{turn_id: other}, turn_id) when other != turn_id, do: true
  defp opens_exchange?(%{role: "assistant"} = before, _turn_id), do: final_answer?(before)
  defp opens_exchange?(_before, _turn_id), do: false

  # An assistant message that ends an exchange: no tool call, no pause.
  defp final_answer?(%{role: "assistant", content: %ToolCallResponse{tool_calls: [_ | _]}}),
    do: false

  defp final_answer?(%{role: "assistant", content: %ToolCallResponse{} = response}),
    do: not ToolCallResponse.paused?(response)

  defp final_answer?(%{role: "assistant"}), do: true
  defp final_answer?(_entry), do: false

  # The caller message's opening (the entry at `task` and the user messages of its turn
  # right after it), then the newest whole rounds after it from the oldest round start
  # whose rounds fit beside the opening in `target`; when none fits, the newest round,
  # rather than an empty history. A round starts at an assistant message of the task's
  # turn that does not follow another one (a paused response's continuation follows it
  # and answers its server tool use), so every kept tool_use keeps its results and every
  # kept result its tool_use. A user message of the turn between the opening and the cut
  # (a follow-up question, a hook's text, the cap notice) is carried forward: kept, in
  # order, right before the cut, and counted against `target` like the opening. When the
  # opening and the newest round are over `target`, the opening's oldest later messages
  # go first (drop_oldest/3); the caller message stays whatever its size. With no round
  # start after the opening, the window keep_count/2 chose (from `start`) is kept.
  defp keep_task_and_rounds(entries, task, start, target) do
    turn_id = Enum.at(entries, task).turn_id

    {opening, rounds} =
      entries
      |> Enum.drop(task)
      |> Enum.split_while(&(&1.role == "user" and &1.turn_id == turn_id))

    starts = round_starts(List.last(opening), rounds, turn_id)
    [caller | later] = opening

    case starts do
      [] ->
        Enum.drop(entries, start)

      _ ->
        {{_pair, newest_round}, _i} = List.last(starts)
        room = target - AgentMemory.entry_tokens(caller) - newest_round
        later = drop_oldest(later, start - task - 1, room)
        cut_rounds([caller | later], rounds, starts, target, turn_id)
    end
  end

  # The opening's later user messages, oldest dropped first while they are over `room`.
  # The newest always stays, and so does every one at or after the window keep_count/2
  # chose (only the first `droppable` can go), so every user message that window keeps
  # stays.
  defp drop_oldest([_oldest | [_ | _] = rest] = later, droppable, room) when droppable > 0 do
    if tokens(later) > room, do: drop_oldest(rest, droppable - 1, room), else: later
  end

  defp drop_oldest(later, _droppable, _room), do: later

  defp cut_rounds(opening, rounds, starts, target, turn_id) do
    room = target - tokens(opening)

    {_round, cut} =
      Enum.find(starts, List.last(starts), fn {{_pair, tokens}, _i} -> tokens <= room end)

    # Every user message of the turn the cut passes is carried, so a kept final answer
    # keeps the message right before it.
    {passed, from_cut} = Enum.split(rounds, cut)
    opening ++ Enum.filter(passed, &turn_user?(&1, turn_id)) ++ from_cut
  end

  defp tokens(entries), do: entries |> Enum.map(&AgentMemory.entry_tokens/1) |> Enum.sum()

  # The rounds after `last_opening` the cut may start at, oldest first, as
  # `{{[before, entry], tokens}, index_in_rounds}`, where `tokens` is what a cut there
  # keeps beside the opening: rounds[i..] and the user messages of the turn before it,
  # which are carried forward.
  defp round_starts(last_opening, rounds, turn_id) do
    # The tokens of rounds[i..], for each i.
    suffix_tokens =
      rounds
      |> Enum.reverse()
      |> Enum.scan(0, &(AgentMemory.entry_tokens(&1) + &2))
      |> Enum.reverse()

    # The tokens of the turn's user messages in rounds[0..i-1], for each i.
    carried_tokens =
      Enum.scan(rounds, 0, fn entry, acc ->
        if turn_user?(entry, turn_id), do: acc + AgentMemory.entry_tokens(entry), else: acc
      end)

    [last_opening | rounds]
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.zip(Enum.zip_with(suffix_tokens, [0 | carried_tokens], &(&1 + &2)))
    |> Enum.with_index()
    |> Enum.filter(fn {{[before, entry], _tokens}, _i} ->
      round_start?(before, entry, turn_id)
    end)
  end

  defp turn_user?(%{role: "user", turn_id: turn_id}, turn_id), do: true
  defp turn_user?(_entry, _turn_id), do: false

  defp round_start?(%{role: "assistant"}, _entry, _turn_id), do: false
  defp round_start?(_before, %{role: "assistant", turn_id: turn_id}, turn_id), do: true
  defp round_start?(_before, _entry, _turn_id), do: false

  defp truncate_with_summary(agent, manager) do
    # Checked before the budget, so a client-less agent fails whatever its size.
    client =
      Map.get(agent, :client) ||
        raise ArgumentError,
              "Normandy.Context.WindowManager.truncate_conversation/2: the :summarize " <>
                "strategy needs the agent's :client, got #{inspect(Map.get(agent, :client))}"

    # Calculate how many recent messages to keep
    target_tokens = manager.max_tokens - manager.reserved_tokens
    current_tokens = estimate_conversation_tokens(agent.memory)

    if current_tokens <= target_tokens do
      {:ok, agent}
    else
      # Keep the low-water share of the target as recent messages (half by default)
      # and summarize the rest
      keep_messages = estimate_messages_for_tokens(agent.memory, low_water(manager))

      # A nil budget is the Summarizer's default.
      Summarizer.compress_conversation(
        client,
        agent,
        [keep_recent: keep_messages] ++ summary_budget(manager)
      )
    end
  end

  # The tokens a compaction keeps: the low-water share of the limit.
  defp low_water(%__MODULE__{} = manager),
    do: floor((manager.max_tokens - manager.reserved_tokens) * manager.low_water)

  defp summary_budget(%__MODULE__{summary_max_tokens: nil}), do: []
  defp summary_budget(%__MODULE__{summary_max_tokens: n}), do: [max_tokens: n]

  # Keep at least 5 messages.
  defp estimate_messages_for_tokens(memory, target_tokens),
    do: memory |> AgentMemory.entry_chain() |> newest_fitting(target_tokens) |> max(5)

  # How many of the newest entries fit in `target_tokens` together (cached estimates).
  defp newest_fitting(entries, target_tokens) do
    entries
    |> Enum.reverse()
    |> Enum.reduce_while({0, 0}, fn entry, {count, tokens} ->
      entry_tokens = AgentMemory.entry_tokens(entry)

      if tokens + entry_tokens <= target_tokens do
        {:cont, {count + 1, tokens + entry_tokens}}
      else
        {:halt, {count, tokens}}
      end
    end)
    |> elem(0)
  end
end
