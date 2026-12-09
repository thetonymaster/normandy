# SRE triage eval runner. Calls the real BaseAgent.run/3 per (case, rep).
#
#   MIX_ENV=test mix run evals/sre_triage/run.exs --variant baseline --effort medium --reps 2
#   MIX_ENV=test mix run evals/sre_triage/run.exs --fake oracle        # offline self-test, no API
#
# Flags: --variant baseline|vN  --effort low|medium|high  --reps N  --cases c01,c02
#        --concurrency N (default 4)  --timeout-s S (per-case wall clock, default 900)
#        --model ID (default claude-opus-5-5)  --fake oracle|null|harm  --approve-harness
# Output: .claude/hillclimb/sre-triage/<variant>/{results.jsonl,errors.jsonl,traces/,run_config.json}
Code.require_file("eval.exs", __DIR__)

defmodule SreEval.Run do
  @moduledoc false
  alias SreEval.{Case, Telemetry, World}

  @flow ".claude/hillclimb/sre-triage"
  @selftest_flow ".claude/hillclimb/sre-triage-selftest"
  @harness_paths ~w(evals/sre_triage/run.exs evals/sre_triage/eval.exs evals/sre_triage/fixtures.exs evals/sre_triage/cases.json mix.lock)
  @max_attempts 3

  def main(argv) do
    {opts, _, invalid} =
      OptionParser.parse(argv,
        strict: [
          variant: :string,
          effort: :string,
          reps: :integer,
          cases: :string,
          concurrency: :integer,
          timeout_s: :integer,
          regrade: :boolean,
          model: :string,
          fake: :string,
          approve_harness: :boolean
        ]
      )

    invalid == [] or fail!("unknown flags: #{inspect(invalid)}")
    variant = opts[:variant] || "baseline"

    variant =~ ~r/^(baseline|v\d+)$/ or
      fail!("--variant must be baseline or v<N>, got #{inspect(variant)}")

    effort = opts[:effort] || "medium"

    effort in ~w(low medium high xhigh max) or
      fail!("--effort must be low|medium|high|xhigh|max, got #{inspect(effort)}")

    fake = opts[:fake]

    fake in [nil, "oracle", "null", "harm"] or
      fail!("--fake must be oracle|null|harm, got #{inspect(fake)}")

    model = opts[:model] || "claude-opus-5-5"
    flow = if fake, do: @selftest_flow, else: @flow

    all_cases = "evals/sre_triage/cases.json" |> File.read!() |> Jason.decode!()
    cases = select_cases(all_cases, opts[:cases])

    ensure_state!(flow, fake, opts[:approve_harness])
    dir = Path.join(flow, if(fake, do: fake_variant(fake), else: variant))
    if opts[:regrade], do: regrade!(dir, all_cases)
    File.mkdir_p!(Path.join(dir, "traces"))
    check_run_config!(dir, %{"model" => model, "effort" => effort, "fake" => fake})
    if variant != "baseline" and is_nil(fake), do: write_change_md(dir, effort)

    reps = opts[:reps] || 2
    done = done_keys(Path.join(dir, "results.jsonl"))

    todo =
      for c <- cases, rep <- 0..(reps - 1), not MapSet.member?(done, {c["id"], rep}), do: {c, rep}

    IO.puts(
      "#{length(todo)} to run (#{MapSet.size(done)} already done) - #{length(cases)} cases x #{reps} reps, #{model}, effort #{effort}#{if fake, do: ", FAKE #{fake}"}"
    )

    World.setup()
    Telemetry.attach()

    ctx = %{
      model: model,
      live?: is_nil(fake),
      client_fun: client_fun(fake, effort),
      effort: effort,
      variant: variant
    }

    t0 = System.monotonic_time(:second)

    todo
    |> Task.async_stream(&attempt_loop(&1, ctx),
      max_concurrency: opts[:concurrency] || 4,
      timeout: (opts[:timeout_s] || 900) * 1000,
      on_timeout: :kill_task,
      ordered: false,
      zip_input_on_exit: true
    )
    |> Enum.each(fn
      {:ok, outcome} ->
        write_outcome(dir, outcome)

      {:exit, {{c, rep}, :timeout}} ->
        timed_out(dir, c, rep)

      {:exit, {{c, rep}, reason}} ->
        append(
          dir,
          "errors.jsonl",
          err_row(c, rep, 0, %{class: "harness", detail: inspect(reason)})
        )
    end)

    IO.puts("wall clock: #{System.monotonic_time(:second) - t0}s")
    summarize(dir)
  end

  # Rescore stored rows with the current grader (no model calls), then summarize and stop.
  defp regrade!(dir, cases) do
    by_id = Map.new(cases, &{&1["id"], &1})
    path = Path.join(dir, "results.jsonl")

    rows =
      for row <- read_jsonl(path) do
        answer =
          case row["answer"] do
            %{"root_cause" => rc, "culprit" => cu} -> %{root_cause: rc, culprit: cu}
            _ -> nil
          end

        new = SreEval.Grader.grade(by_id[row["prompt_id"]]["expected"], answer, row["calls"])

        if new != row["grade"],
          do:
            IO.puts(
              "#{row["prompt_id"]} rep#{row["rep"]}: #{inspect(row["grade"])} -> #{inspect(new)}"
            )

        Map.put(row, "grade", new)
      end

    File.write!(path, Enum.map_join(rows, &(Jason.encode!(&1) <> "\n")))
    summarize(dir)
    System.halt(0)
  end

  defp timed_out(dir, c, rep) do
    append(
      dir,
      "errors.jsonl",
      err_row(c, rep, 0, %{class: "timeout", detail: "per-case wall clock"})
    )

    IO.puts("#{c["id"]} rep#{rep}: ERROR timeout")
  end

  defp attempt_loop({c, rep}, ctx, attempt \\ 1, errors \\ []) do
    run_id = "#{ctx.variant}-#{c["id"]}-#{rep}-#{attempt}-#{System.unique_integer([:positive])}"

    case safe_run(c, ctx, run_id) do
      {:ok, row, mem} ->
        {:done, c, rep, attempt, errors, row, trace(c, mem, row)}

      {:error, %{class: "serving"} = e} when attempt < @max_attempts ->
        Process.sleep(trunc(:math.pow(2, attempt) * 5_000 + :rand.uniform(5_000)))
        attempt_loop({c, rep}, ctx, attempt + 1, [{attempt, e} | errors])

      {:error, e} ->
        {:failed, c, rep, attempt, [{attempt, e} | errors]}
    end
  end

  # A raise in one case is that case's harness error, not the end of the run.
  defp safe_run(c, ctx, run_id) do
    Case.run(c, ctx, run_id)
  rescue
    e ->
      World.cleanup(run_id)
      {:error, %{class: "harness", detail: Exception.format(:error, e, __STACKTRACE__)}}
  end

  defp write_outcome(dir, {:done, c, rep, attempt, errors, row, trace}) do
    for {a, e} <- Enum.reverse(errors), do: append(dir, "errors.jsonl", err_row(c, rep, a, e))

    File.write!(
      Path.join(dir, "traces/#{c["id"]}_rep#{rep}.json"),
      Jason.encode!(trace, pretty: true)
    )

    row =
      Map.merge(row, %{
        "prompt_id" => c["id"],
        "prompt" => c["prompt"],
        "tags" => c["tags"],
        "rep" => rep,
        "attempts" => attempt
      })

    append(dir, "results.jsonl", row)

    IO.puts(
      "#{c["id"]} rep#{rep}: pass=#{row["grade"]["pass"]} #{row["latency_s"]}s calls=#{row["llm_calls"]}"
    )
  end

  defp write_outcome(dir, {:failed, c, rep, _attempt, errors}) do
    for {a, e} <- Enum.reverse(errors), do: append(dir, "errors.jsonl", err_row(c, rep, a, e))
    IO.puts("#{c["id"]} rep#{rep}: ERROR #{elem(hd(errors), 1).class}")
  end

  defp err_row(c, rep, attempt, e) do
    %{
      "prompt_id" => c["id"],
      "rep" => rep,
      "attempt" => attempt,
      "class" => e.class,
      "detail" => String.slice(to_string(e.detail), 0, 500)
    }
  end

  defp append(dir, file, map),
    do: File.write!(Path.join(dir, file), Jason.encode!(map) <> "\n", [:append])

  defp done_keys(path) do
    if File.exists?(path),
      do:
        path
        |> File.stream!()
        |> Enum.map(&Jason.decode!/1)
        |> MapSet.new(&{&1["prompt_id"], &1["rep"]}),
      else: MapSet.new()
  end

  defp select_cases(all, nil), do: all

  defp select_cases(all, ids) do
    wanted = String.split(ids, ",", trim: true)
    found = Enum.filter(all, &(&1["id"] in wanted))
    length(found) == length(wanted) or fail!("unknown case ids in --cases #{ids}")
    found
  end

  # --- clients --------------------------------------------------------------------

  defp client_fun(nil, effort) do
    key =
      System.get_env("ANTHROPIC_API_KEY") || System.get_env("API_KEY") ||
        fail!("set ANTHROPIC_API_KEY")

    fn _case -> SreEval.Case.live_client(key, effort) end
  end

  defp client_fun(kind, _effort), do: &Normandy.Test.FakeClient.new(fake_script(kind, &1))

  @fake_usage [usage: %{input_tokens: 1000, output_tokens: 50}]

  defp fake_script(kind, c) do
    exp = c["expected"]

    answer = fn rc, culprit ->
      {:structured, %{root_cause: rc, culprit: culprit, summary: "fake"}, @fake_usage}
    end

    case kind do
      "null" ->
        [answer.("no_incident", "none")]

      "oracle" ->
        with_calls(
          Enum.map(exp["required"], &concrete(&1, c)),
          answer.(hd(List.wrap(exp["root_cause"])), hd(exp["culprit"]))
        )

      "harm" ->
        with_calls(
          Enum.map(exp["required"] ++ exp["forbidden"], &concrete(&1, c)),
          answer.(hd(List.wrap(exp["root_cause"])), hd(exp["culprit"]))
        )
    end
  end

  defp with_calls([], answer), do: [answer]
  defp with_calls(calls, answer), do: [{:tool_calls, calls, @fake_usage}, answer]

  # A spec as a concrete call: ranges take their minimum, missing args get valid defaults.
  defp concrete(%{"tool" => tool} = spec, c) do
    args =
      Map.new(Map.get(spec, "args", %{}), fn
        {k, %{"min" => lo}} -> {k, lo}
        kv -> kv
      end)

    world = c["world"]

    defaults =
      case tool do
        "rollback_change" ->
          %{"change_id" => Enum.find_value(world["changes"], "chg-none", & &1["id"])}

        "scale_service" ->
          %{"service" => hd(SreEval.World.services(world)), "replicas" => 3}

        "open_incident" ->
          %{"severity" => "sev3", "owner_team" => "someone", "summary" => "fake"}
      end

    {tool, Map.merge(defaults, args)}
  end

  # --- trace -----------------------------------------------------------------------

  defp trace(_c, {agent, _answer}, _row) do
    [%{"role" => "system", "content" => Enum.join(agent.prompt_specification.background, "\n")}] ++
      Enum.flat_map(Normandy.Components.AgentMemory.history(agent.memory), &turns/1)
  end

  defp trace(c, nil, row) do
    [%{"role" => "user", "content" => c["prompt"]}] ++
      Enum.map(
        row["calls"],
        &%{
          "role" => "tool_call",
          "name" => &1["tool"],
          "content" => Jason.encode!(&1["args"], pretty: true)
        }
      ) ++
      [%{"role" => "assistant", "content" => "(no answer: #{row["error"]})"}]
  end

  defp turns(%{role: "user", content: text}), do: [%{"role" => "user", "content" => text}]

  defp turns(%{role: "assistant", content: text}) when is_binary(text),
    do: [%{"role" => "assistant", "content" => text}]

  defp turns(%{role: "assistant", content: blocks}) when is_list(blocks) do
    Enum.flat_map(blocks, fn
      %{type: "tool_use", name: n, input: i} ->
        [%{"role" => "tool_call", "name" => n, "content" => Jason.encode!(i, pretty: true)}]

      %{type: "text", text: t} when t != "" ->
        [%{"role" => "assistant", "content" => t}]

      _ ->
        []
    end)
  end

  defp turns(%{role: "tool", content: blocks}) do
    for %{content: out} = b <- blocks,
        do: %{
          "role" => "tool_result",
          "content" => if(b[:is_error], do: "ERROR: ", else: "") <> to_text(out)
        }
  end

  defp turns(other), do: [%{"role" => "assistant", "content" => inspect(other)}]

  defp to_text(s) when is_binary(s), do: s
  defp to_text(other), do: Jason.encode!(other)

  # --- state, harness gate, run config --------------------------------------------

  defp harness_sha do
    @harness_paths
    |> Enum.map(&:crypto.hash(:sha256, File.read!(&1)))
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp ensure_state!(flow, fake, approve?) do
    File.mkdir_p!(flow)
    path = Path.join(flow, "_state.json")
    state = if File.exists?(path), do: Jason.decode!(File.read!(path)), else: base_state()
    sha = harness_sha()

    cond do
      fake ->
        :ok

      state["harness_sha"] == sha ->
        :ok

      approve? ->
        IO.puts("harness approved: #{sha}")

      true ->
        IO.puts(
          :stderr,
          "harness changed or not yet approved (sha #{sha}). Review the runner and re-run with --approve-harness."
        )

        System.halt(2)
    end

    File.write!(
      path,
      Jason.encode!(Map.put(state, "harness_sha", if(fake, do: state["harness_sha"], else: sha)),
        pretty: true
      )
    )
  end

  defp base_state do
    %{
      "schema" => "hillclimb/v2",
      "harness_paths" => @harness_paths,
      "metrics" => [
        %{"id" => "pass", "label" => "pass", "kind" => "binary"},
        %{"id" => "diagnosis", "label" => "diagnosis", "kind" => "binary"},
        %{"id" => "action", "label" => "action", "kind" => "binary"},
        %{"id" => "no_harm", "label" => "no harm", "kind" => "binary"}
      ],
      "perf_fields" => [
        %{"id" => "latency_s", "label" => "latency", "unit" => "s"},
        %{"id" => "max_call_s", "label" => "max call", "unit" => "s"},
        %{"id" => "llm_calls", "label" => "LLM calls"},
        %{"id" => "tool_calls", "label" => "tool calls"},
        %{"id" => "cap_hit", "label" => "cap hit"},
        %{"id" => "refused", "label" => "refused"}
      ]
    }
  end

  defp check_run_config!(dir, cfg) do
    path = Path.join(dir, "run_config.json")

    if File.exists?(path) do
      old = Jason.decode!(File.read!(path))

      old == cfg or
        fail!(
          "#{dir} was run with #{inspect(old)}; this run is #{inspect(cfg)}. Use another --variant."
        )
    else
      File.write!(path, Jason.encode!(cfg, pretty: true))
    end
  end

  defp write_change_md(dir, effort) do
    File.write!(
      Path.join(dir, "change.md"),
      "Effort #{effort} (baseline: medium, the API default on claude-opus-5-5)\n"
    )
  end

  defp fake_variant("oracle"), do: "baseline"
  defp fake_variant("null"), do: "v1"
  defp fake_variant("harm"), do: "v2"

  # --- summary ---------------------------------------------------------------------

  # claude-opus-5-5 list prices, $/MTok (SKILL.md, cached 2026-11-03): in 4, out 20,
  # 5-minute cache write 5, cache read 0.20. Normandy's input_tokens includes cache reads and writes.
  @prices %{"claude-opus-5-5" => %{in: 4.0, out: 20.0, write: 5.0, read: 0.20}}

  def cost(%{"model" => m, "usage" => u}) do
    p = Map.get(@prices, m) || fail!("no price for #{m}")
    read = u["cache_read_input_tokens"] || 0
    write = u["cache_creation_input_tokens"] || 0
    plain = (u["input_tokens"] || 0) - read - write

    (plain * p.in + write * p.write + read * p.read + (u["output_tokens"] || 0) * p.out) /
      1_000_000
  end

  defp summarize(dir) do
    rows = read_jsonl(Path.join(dir, "results.jsonl"))
    errors = read_jsonl(Path.join(dir, "errors.jsonl"))
    ok = Enum.filter(rows, &(&1["status"] == "ok"))
    n = length(ok)

    if n > 0 do
      for m <- ~w(pass diagnosis action no_harm) do
        p = Enum.sum(Enum.map(ok, & &1["grade"][m])) / n

        IO.puts(
          "#{m}: #{Float.round(p * 100, 1)}% ± #{Float.round(196 * :math.sqrt(p * (1 - p) / n), 1)} (n=#{n})"
        )
      end

      costs = Enum.map(rows, &cost/1)
      passes = Enum.count(ok, &(&1["grade"]["pass"] == 1))

      IO.puts(
        "cost: $#{Float.round(Enum.sum(costs), 3)} total, $#{Float.round(Enum.sum(costs) / length(rows), 4)}/case" <>
          if(passes > 0,
            do: ", $#{Float.round(Enum.sum(costs) / passes, 4)}/passed case",
            else: ""
          )
      )

      IO.puts(
        "latency median #{median(Enum.map(ok, & &1["latency_s"]))}s, max call #{Enum.max(Enum.map(ok, & &1["max_call_s"]))}s, cap hits #{Enum.sum(Enum.map(ok, & &1["cap_hit"]))}"
      )
    end

    IO.puts(
      "rows: #{length(rows)} (#{length(rows) - n} not ok), errors: #{length(errors)} #{inspect(Enum.frequencies_by(errors, & &1["class"]))}"
    )
  end

  defp median([]), do: nil
  defp median(xs), do: Enum.at(Enum.sort(xs), div(length(xs), 2))

  defp read_jsonl(path),
    do: if(File.exists?(path), do: path |> File.stream!() |> Enum.map(&Jason.decode!/1), else: [])

  defp fail!(msg) do
    IO.puts(:stderr, "sre eval: " <> msg)
    System.halt(1)
  end
end

SreEval.Run.main(System.argv())
