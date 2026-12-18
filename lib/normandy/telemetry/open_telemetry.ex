# Compiled only when opentelemetry_api is available (an `optional` dep).
if Code.ensure_loaded?(:otel_tracer) do
  defmodule Normandy.Telemetry.OpenTelemetry do
    @moduledoc """
    Turns Normandy's `:telemetry` events into OpenTelemetry spans.

    Normandy emits `:telemetry` events (`Normandy.Telemetry`) and no spans of its own.
    `attach/0` adds one handler that opens an OTel span on each `:start` and ends it on
    the matching `:stop` or `:exception`. Your own `:telemetry` handlers keep working.

    ## Setup

    Add the OpenTelemetry API, SDK and an exporter to your application. This module exists
    only when `:opentelemetry_api` is a dependency; if you add it after Normandy was
    compiled, run `mix deps.compile normandy --force`.

        {:opentelemetry_exporter, "~> 1.8"},
        {:opentelemetry, "~> 1.5"},
        {:opentelemetry_api, "~> 1.4"}

    Point the exporter at your collector:

        config :opentelemetry, span_processor: :batch, traces_exporter: :otlp

        config :opentelemetry_exporter,
          otlp_protocol: :http_protobuf,
          otlp_endpoint: "http://localhost:4318"

    Attach once, before your supervision tree starts:

        def start(_type, _args) do
          :ok = Normandy.Telemetry.OpenTelemetry.attach()
          Supervisor.start_link(children(), strategy: :one_for_one)
        end

    ## Spans

    | Span | Event | Kind |
    |---|---|---|
    | `invoke_agent {agent}` | `[:normandy, :agent, :run]` | internal |
    | `chat {model}` | `[:normandy, :agent, :llm_call]` | client |
    | `chat {model} request` | `[:normandy, :llm, :request]` | client |
    | `execute_tool {tool}` | `[:normandy, :tool, :execute]` | internal |
    | `memory {command}` | `[:normandy, :memory, :command]` | internal |
    | `hook {event}` | `[:normandy, :hook]` | internal |
    | `invoke_workflow {workflow}` | `[:normandy, :workflow, :run]` | internal |
    | `a2a.request` | `[:normandy, :a2a, :request]` | server |
    | `await_approval` | `[:normandy, :turn, :approval]` | internal |

    A span nests under the span current in the process, so a run started inside a Phoenix
    request or an Oban job that is traced joins that trace. Attributes follow "OpenTelemetry
    GenAI mapping" in `Normandy.Telemetry`; the rest are named `normandy.*`.

    These events become span events on the current span, and are dropped when there is none:
    tool `:denied` and `:result_truncated`, approval `:expired`, subscriber `:exception`,
    `:compaction`, guardrail `:violation` and `:decision`, JSON `:fallback`, and retry
    `:attempt`. The other events in the catalogue belong to no trace and are not bridged.

    ## Counting tokens

    The same tokens are on three nested spans: the run (its total), each `chat {model}` and
    each `chat {model} request` behind it. Sum one kind only. Only request spans have
    `normandy.request_kind`, so `gen_ai.operation.name = "chat"` without that attribute
    counts each call once.

    ## Errors and content

    A failed span has status error and an `error.type`. The message is never exported: it
    can embed provider output. No prompt, answer or tool input is exported either.

    A run that a coordinator kills (`Reactive.race/3`, a timeout) is recorded as a
    `normandy.agent.run.killed` event on the coordinator's current span. Its own spans were
    open in the process that died and are never exported. See "Known limits" in
    `Normandy.Telemetry`.
    """

    require Logger

    alias Normandy.Telemetry.OpenTelemetry.Attributes

    @handler_id "normandy-opentelemetry"
    @open_key {__MODULE__, :open}

    @spans [
      [:normandy, :agent, :run],
      [:normandy, :agent, :llm_call],
      [:normandy, :llm, :request],
      [:normandy, :tool, :execute],
      [:normandy, :memory, :command],
      [:normandy, :hook],
      [:normandy, :workflow, :run],
      [:normandy, :a2a, :request],
      [:normandy, :turn, :approval]
    ]

    @points [
      [:normandy, :tool, :denied],
      [:normandy, :tool, :result_truncated],
      [:normandy, :turn, :approval, :expired],
      [:normandy, :turn, :subscriber, :exception],
      [:normandy, :agent, :compaction],
      [:normandy, :agent, :guardrail, :violation],
      [:normandy, :agent, :guardrail, :decision],
      [:normandy, :json_deserializer, :fallback],
      [:normandy, :retry, :attempt]
    ]

    @doc """
    Attaches the bridge. Returns `{:error, :already_exists}` when it is attached already.

    A span whose `:start` fired before this call is not exported.
    """
    @spec attach() :: :ok | {:error, :already_exists}
    def attach do
      events = for(span <- @spans, phase <- [:start, :stop, :exception], do: span ++ [phase])
      version = :normandy |> Application.spec(:vsn) |> to_string()

      :telemetry.attach_many(@handler_id, events ++ @points, &__MODULE__.handle_event/4, %{
        tracer: {:normandy, version, :undefined}
      })
    end

    @doc """
    Detaches the bridge. Returns `{:error, :not_found}` when it is not attached.

    Spans open at that moment are never exported.
    """
    @spec detach() :: :ok | {:error, :not_found}
    def detach, do: :telemetry.detach(@handler_id)

    @doc false
    # :telemetry detaches a handler that raises, for the whole node and for good, so one
    # bad event would end all tracing. The failure is logged and costs that span only. The
    # log names the failure's type: its message could hold metadata.
    def handle_event(event, measurements, meta, config) do
      handle(event, measurements, meta, config)
    catch
      kind, reason ->
        type = Attributes.error_type(:exception, %{reason: reason})
        Logger.error("OpenTelemetry bridge failed on #{inspect(event)}: #{kind} #{type}")
    end

    defp handle(event, measurements, meta, _config) when event in @points,
      do: add_event(event, Attributes.point(measurements, meta))

    defp handle(event, measurements, meta, config) do
      {prefix, [phase]} = Enum.split(event, -1)

      case {phase, meta} do
        {:start, _meta} ->
          open(prefix, measurements, meta, config)

        {phase, %{telemetry_span_context: ref}} ->
          close(ref, prefix, phase, measurements, meta)

        # The one event with no span context: a coordinator reporting, from its own
        # process, a run it killed (Normandy.Telemetry, "Killed runs").
        {:exception, %{reason: :killed}} ->
          add_event(prefix ++ [:killed], Attributes.point(%{}, meta))
      end
    end

    # Open spans are kept in the process that fired :start, which also fires :stop. Times
    # are the event's own, so a span lasts what Normandy measured.
    defp open(prefix, %{monotonic_time: time}, %{telemetry_span_context: ref} = meta, config) do
      parent = :otel_ctx.get_current()

      span =
        :otel_tracer.start_span(
          parent,
          :opentelemetry.get_tracer(config.tracer),
          Attributes.name(prefix, meta),
          %{
            start_time: time,
            kind: Attributes.kind(prefix),
            attributes: Attributes.start(prefix, meta)
          }
        )

      token = :otel_ctx.attach(:otel_tracer.set_current_span(parent, span))
      Process.put(@open_key, Map.put(open_spans(), ref, {span, token}))
      :ok
    end

    defp close(ref, prefix, phase, %{monotonic_time: time} = measurements, meta) do
      case Map.pop(open_spans(), ref) do
        # Started before attach/0.
        {nil, _open} ->
          :ok

        {{span, token}, open} ->
          Process.put(@open_key, open)
          _ = :otel_ctx.detach(token)
          _ = :otel_span.set_attributes(span, Attributes.stop(prefix, measurements, meta))
          set_error(span, Attributes.error_type(phase, meta))
          _ = :otel_span.end_span(span, time)
          :ok
      end
    end

    defp open_spans, do: Process.get(@open_key, %{})

    defp set_error(_span, nil), do: :ok

    defp set_error(span, type) do
      _ = :otel_span.set_attribute(span, "error.type", type)
      _ = :otel_span.set_status(span, :opentelemetry.status(:error, type))
      :ok
    end

    defp add_event(event, attributes) do
      span = :otel_tracer.current_span_ctx(:otel_ctx.get_current())
      _ = :otel_span.add_event(span, Enum.map_join(event, ".", &Atom.to_string/1), attributes)
      :ok
    end
  end
end
