defmodule Normandy.Components.DateTimeProvider do
  @moduledoc """
  Context provider that supplies today's UTC date to agents.

  This provider can be registered with an agent to automatically include
  the current date in the system prompt. It reports the date, not the time: a
  value that changes on every call would invalidate the prompt cache from the
  context providers' block onwards (see "Long-lived sessions").

  ## Example

      # Create a provider instance
      provider = %Normandy.Components.DateTimeProvider{}

      # Register with an agent
      agent = BaseAgent.register_context_provider(agent, "datetime", provider)

  The provider will add a section to the system prompt like:

      ## Current Date
      2026-09-30

  ## Long-lived sessions

  Context providers are sent after the static system prompt, as their own block. When
  a session crosses UTC midnight, the new date changes that block: the next call reads
  the whole conversation after it again at full price (the tools and the static system
  prompt stay cached), and the earlier thinking blocks are left out of the request. A
  session that lasts longer than a day (a `Normandy.Agents.Turn.Server` session, for
  example) can date each turn's input instead. The date then arrives at the end of the
  conversation with each new turn, and a new day changes nothing already sent. The
  example dates text input only; any other input (a list of content blocks, for
  example) passes through undated:

      defmodule MyApp.Hooks.DateStamp do
        use Normandy.Behaviours.Hooks

        alias Normandy.Agents.BaseAgentInputSchema

        @impl true
        def on_prompt(%BaseAgentInputSchema{chat_message: text} = input, _ctx, _opts)
            when is_binary(text),
            do: {:cont, %{input | chat_message: stamp(text)}}

        def on_prompt(text, _ctx, _opts) when is_binary(text), do: {:cont, stamp(text)}
        def on_prompt(input, _ctx, _opts), do: {:cont, input}

        defp stamp(text), do: "[today: \#{Date.utc_today()}] " <> text
      end

  Register the hook with `behaviours: %Normandy.Behaviours.Config{hooks:
  [{MyApp.Hooks.DateStamp, []}]}` in place of this provider. See the hooks guide.
  Earlier turns keep the dates they were sent with, so the model can also see that
  time has passed.
  """

  @type t :: %__MODULE__{}

  defstruct []

  defimpl Normandy.Components.ContextProvider do
    @doc """
    Returns the title for the date context section.
    """
    def title(_provider) do
      "Current Date"
    end

    @doc """
    Returns today's UTC date (ISO 8601). Date only: the text changes once a day,
    so the system prompt stays a stable, cacheable prefix.
    """
    def get_info(_provider) do
      Date.utc_today() |> Date.to_iso8601()
    end
  end
end
