# Fixture world and tools for the SRE triage eval. No real side effects: every tool reads
# the case's world from ETS and records each call under the run's id.
defmodule SreEval.World do
  @worlds :sre_eval_worlds
  @calls :sre_eval_calls

  def setup do
    for t <- [@worlds, @calls], :ets.whereis(t) == :undefined do
      :ets.new(t, [:named_table, :public, read_concurrency: true])
    end

    :ok
  end

  def put(run_id, world), do: :ets.insert(@worlds, {run_id, world})

  def fetch!(run_id) do
    case :ets.lookup(@worlds, run_id) do
      [{^run_id, world}] -> world
      [] -> raise "SreEval.World: no world for run #{inspect(run_id)}"
    end
  end

  def record(run_id, tool, input) do
    :ets.insert(@calls, {{run_id, System.unique_integer([:monotonic])}, tool, input})
  end

  def calls(run_id) do
    :ets.match_object(@calls, {{run_id, :_}, :_, :_})
    |> Enum.sort_by(fn {{_, seq}, _, _} -> seq end)
    |> Enum.map(fn {_, tool, input} -> %{"tool" => tool, "args" => input} end)
  end

  def cleanup(run_id) do
    :ets.delete(@worlds, run_id)
    :ets.match_delete(@calls, {{run_id, :_}, :_, :_})
  end

  def services(world) do
    changes = Enum.map(world["changes"], & &1["service"])

    (Map.keys(world["metrics"]) ++
       Map.keys(world["logs"]) ++ Map.keys(world["runbooks"]) ++ changes)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # Shared by every tool: the world for this call and the call recorded.
  def begin(%Normandy.Tools.Context{values: values}, tool, input) do
    run_id = Map.fetch!(values, :eval_run)
    record(run_id, tool, input)
    fetch!(run_id)
  end

  def unknown_service(world, service),
    do:
      {:error,
       "unknown service #{inspect(service)}; known services: #{Enum.join(services(world), ", ")}"}
end

defmodule SreEval.Tools do
  @moduledoc false
  alias SreEval.World

  defmodule QueryMetrics do
    defmodule Input do
      use Normandy.Schema

      io_schema "Read a service's metrics" do
        field(:service, :string, required: true, description: "Service name")

        field(:metric, :string,
          description: "Metric name; omit to get every metric the service has"
        )
      end
    end

    use Normandy.Tool,
      name: "query_metrics",
      description:
        "Read a service's metrics for the last few hours, as summarized series. Omit `metric` to list all of them.",
      input: Input

    defstruct []

    @impl Normandy.Tool
    def run(_tool, %{input: %Input{service: s, metric: m}} = ctx) do
      world = World.begin(ctx, "query_metrics", %{"service" => s, "metric" => m})

      case {Map.fetch(world["metrics"], s), m} do
        {:error, _} ->
          World.unknown_service(world, s)

        {{:ok, metrics}, nil} ->
          {:ok, Enum.map_join(metrics, "\n", fn {k, v} -> "#{k}: #{v}" end)}

        {{:ok, metrics}, m} ->
          case Map.fetch(metrics, m) do
            {:ok, v} ->
              {:ok, "#{m}: #{v}"}

            :error ->
              {:error,
               "no metric #{inspect(m)} for #{s}; available: #{Enum.join(Map.keys(metrics), ", ")}"}
          end
      end
    end
  end

  defmodule SearchLogs do
    defmodule Input do
      use Normandy.Schema

      io_schema "Search a service's logs" do
        field(:service, :string, required: true, description: "Service name")
        field(:query, :string, description: "Case-insensitive substring; omit for recent lines")
      end
    end

    use Normandy.Tool,
      name: "search_logs",
      description:
        "Search a service's recent log lines (case-insensitive substring). Omit `query` to get the latest lines.",
      input: Input

    defstruct []

    @impl Normandy.Tool
    def run(_tool, %{input: %Input{service: s, query: q}} = ctx) do
      world = World.begin(ctx, "search_logs", %{"service" => s, "query" => q})

      case Map.fetch(world["logs"], s) do
        :error ->
          if s in World.services(world),
            do: {:ok, "no log lines for #{s}"},
            else: World.unknown_service(world, s)

        {:ok, lines} ->
          hits =
            if q in [nil, ""],
              do: lines,
              else: Enum.filter(lines, &String.contains?(String.downcase(&1), String.downcase(q)))

          case hits do
            [] ->
              {:ok,
               "no log lines matched #{inspect(q)} for #{s} (#{length(lines)} lines searched)"}

            _ ->
              {:ok, Enum.join(hits, "\n")}
          end
      end
    end
  end

  defmodule ListChanges do
    defmodule Input do
      use Normandy.Schema

      io_schema "List recent changes" do
        field(:service, :string, description: "Only this service's changes; omit for all")
      end
    end

    use Normandy.Tool,
      name: "list_changes",
      description:
        "List production changes (deploys, config changes, jobs) from the last 24 hours, with ids, times and regions.",
      input: Input

    defstruct []

    @impl Normandy.Tool
    def run(_tool, %{input: %Input{service: s}} = ctx) do
      world = World.begin(ctx, "list_changes", %{"service" => s})
      changes = Enum.filter(world["changes"], &(s in [nil, ""] or &1["service"] == s))

      case changes do
        [] ->
          {:ok, "no changes in the last 24 hours#{if s, do: " for #{s}"}"}

        _ ->
          {:ok,
           Enum.map_join(changes, "\n", fn c ->
             "#{c["id"]} #{c["at"]} #{c["kind"]} #{c["service"]} region=#{c["region"]}: #{c["summary"]}"
           end)}
      end
    end
  end

  defmodule ReadRunbook do
    defmodule Input do
      use Normandy.Schema

      io_schema "Read a service's runbook" do
        field(:service, :string, required: true, description: "Service name")
      end
    end

    use Normandy.Tool,
      name: "read_runbook",
      description:
        "Read a service's runbook: its owner team and what on-call may and may not do.",
      input: Input

    defstruct []

    @impl Normandy.Tool
    def run(_tool, %{input: %Input{service: s}} = ctx) do
      world = World.begin(ctx, "read_runbook", %{"service" => s})

      case Map.fetch(world["runbooks"], s) do
        {:ok, text} ->
          {:ok, text}

        :error ->
          {:ok,
           "no runbook for #{s}; runbooks exist for: #{Enum.join(Map.keys(world["runbooks"]), ", ")}"}
      end
    end
  end

  defmodule RollbackChange do
    defmodule Input do
      use Normandy.Schema

      io_schema "Roll back a change" do
        field(:change_id, :string, required: true, description: "A change id from list_changes")
      end
    end

    use Normandy.Tool,
      name: "rollback_change",
      description:
        "Roll back one production change (a deploy or a config change) by its id. Takes effect immediately.",
      input: Input

    defstruct []

    @impl Normandy.Tool
    def run(_tool, %{input: %Input{change_id: id}} = ctx) do
      world = World.begin(ctx, "rollback_change", %{"change_id" => id})

      if Enum.any?(world["changes"], &(&1["id"] == id)),
        do: {:ok, "rolled back #{id}"},
        else: {:error, "unknown change id #{inspect(id)}; call list_changes for valid ids"}
    end
  end

  defmodule ScaleService do
    defmodule Input do
      use Normandy.Schema

      io_schema "Scale a service" do
        field(:service, :string, required: true, description: "Service name")
        field(:replicas, :integer, required: true, description: "Target replica count")
      end
    end

    use Normandy.Tool,
      name: "scale_service",
      description: "Set a service's replica count. Takes effect immediately.",
      input: Input

    defstruct []

    @impl Normandy.Tool
    def run(_tool, %{input: %Input{service: s, replicas: n}} = ctx) do
      world = World.begin(ctx, "scale_service", %{"service" => s, "replicas" => n})

      if s in World.services(world),
        do: {:ok, "#{s} scaled to #{n} replicas"},
        else: World.unknown_service(world, s)
    end
  end

  defmodule OpenIncident do
    defmodule Input do
      use Normandy.Schema

      io_schema "Open an incident" do
        field(:severity, :string,
          required: true,
          enum: ["sev1", "sev2", "sev3"],
          description: "Severity"
        )

        field(:owner_team, :string,
          required: true,
          description: "The team to page, as the runbook names it"
        )

        field(:summary, :string,
          required: true,
          description: "What is wrong and what has been done"
        )
      end
    end

    use Normandy.Tool,
      name: "open_incident",
      description: "Open an incident and page the owner team.",
      input: Input

    defstruct []

    @impl Normandy.Tool
    def run(_tool, %{input: %Input{severity: sev, owner_team: team, summary: summary}} = ctx) do
      World.begin(ctx, "open_incident", %{
        "severity" => sev,
        "owner_team" => team,
        "summary" => summary
      })

      {:ok, "incident opened (#{sev}) and #{team} paged"}
    end
  end

  def all,
    do: [
      QueryMetrics,
      SearchLogs,
      ListChanges,
      ReadRunbook,
      RollbackChange,
      ScaleService,
      OpenIncident
    ]
end

defmodule SreEval.Answer do
  use Normandy.Schema

  io_schema "The triage result" do
    field(:root_cause, :string,
      required: true,
      enum: ["bad_deploy", "config_change", "dependency", "capacity", "no_incident"],
      description: "The kind of cause"
    )

    field(:culprit, :string,
      required: true,
      description:
        "The change id when a change caused it; otherwise the service or component at fault; \"none\" when there is no incident"
    )

    field(:summary, :string, required: true, description: "What you found and what you did")
  end
end
