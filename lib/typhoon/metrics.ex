defmodule Typhoon.Metrics do
  @moduledoc """
  Collects per-step and per-scenario metrics for a run and prints a summary.

  Every virtual user runs in its own process and emits samples concurrently, so
  storage is a single public ETS table written with atomic `update_counter`
  operations — no GenServer bottleneck. `start_run/0` creates the table,
  `record_step/3` and `record_scenario/2` accumulate into it, `summary/1`
  formats it for stdout, and `stop_run/0` tears it down.

  Latency is stored as log-bucketed histogram counts (see Typhoon.Histogram), so
  memory is bounded regardless of throughput. Recording is a no-op when no run is
  active (e.g. when a step function is invoked directly in a unit test), so
  instrumentation never fails outside a run.

  Throughput (steps/sec, replays/sec) is derived at summary time from a monotonic
  start stamp taken in `start_run/0` and the wall-clock window up to the summary.
  For a closed-model tester (where users are configured and the req/sec metric is an outcome)
  this is a "did the generator keep up" figure rather
  than a dialed-in target; per-step steps/sec also *is* requests/sec when a user
  isolates a single request in its own step.

  ETS key layout (integer counters, except the run-start stamp):

      {:step_count, name}                => executions
      {:step_error, name}                => failed executions
      {:step_bucket, name, bucket_index} => latency histogram count
      {:scenario_completed}              => scenario replays completed
      {:scenario_cut_off}                => replays not started (deadline)
      {:scenario_bucket, bucket_index}   => scenario-duration histogram count
      {:step_name, name}                 => 1 (set of seen step names)
      {:run_start_us}                    => monotonic start time (μs), not a count
  """

  @table :typhoon_metrics

  @doc "Creates a fresh metrics table for a run, replacing any previous one."
  def start_run do
    stop_run()

    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      write_concurrency: true,
      read_concurrency: true
    ])

    # Anchor the wall-clock window used to derive throughput at summary time.
    :ets.insert(@table, {:run_start_us, System.monotonic_time(:microsecond)})

    :ok
  end

  @doc "Deletes the metrics table if it exists."
  def stop_run do
    if :ets.whereis(@table) != :undefined, do: :ets.delete(@table)
    :ok
  end

  @doc """
  Records one step execution: bumps its count (and error count when [outcome] is
  `:error`) and adds [duration_us] to its latency histogram. No-op if no run is
  active.
  """
  def record_step(name, duration_us, outcome) do
    if active?() do
      bump({:step_count, name})
      bump({:step_name, name})
      if outcome == :error, do: bump({:step_error, name})
      bump({:step_bucket, name, Typhoon.Histogram.bucket_index(duration_us)})
    end

    :ok
  end

  @doc """
  Records one scenario replay. [status] is `:completed` (finished a full replay)
  or `:cut_off` (deadline reached before it could run). Completed replays add
  their [duration_us] to the scenario-duration histogram. No-op if no run active.
  """
  def record_scenario(duration_us, status \\ :completed) do
    if active?() do
      case status do
        :completed ->
          bump({:scenario_completed})
          bump({:scenario_bucket, Typhoon.Histogram.bucket_index(duration_us)})

        :cut_off ->
          bump({:scenario_cut_off})
      end
    end

    :ok
  end

  # Atomic concurrent increment; seeds the counter to 0 then adds 1 if absent.
  defp bump(key), do: :ets.update_counter(@table, key, {2, 1}, {key, 0})

  defp active?, do: :ets.whereis(@table) != :undefined

  @doc """
  Builds and prints the end-of-run summary to stdout for the given scenario
  [description]. Returns `:ok`. No-op (prints nothing) if no run is active.
  """
  def summary(description, steps) do
    if active?() do
      step_names = steps |> Enum.map(fn step -> step.name end)
      IO.puts(format_summary(description, step_names))
    end

    :ok
  end

  @doc false
  # Formatting is split out so it can be unit-tested without touching stdout.
  def format_summary(description, step_names) do
    # Internal steps (delays) carry a nil name and are not measured, so drop them
    # before building rows or sizing the column.
    names = Enum.reject(step_names, &is_nil/1)
    elapsed_s = run_elapsed_us() / 1_000_000
    step_rows = Enum.map(names, &step_row(&1, elapsed_s))

    completed = counter({:scenario_completed})
    cut_off = counter({:scenario_cut_off})
    total_execs = Enum.sum(Enum.map(step_rows, & &1.execs))
    total_errors = Enum.sum(Enum.map(step_rows, & &1.errors))
    error_rate = if total_execs > 0, do: total_errors / total_execs * 100, else: 0.0
    replays_per_sec = per_sec(completed, elapsed_s)

    # Widen the column to the longest step name, but never narrower than the
    # "step" header itself. max/2 with a floor also covers the no-steps case,
    # where max_by/2 on an empty list would raise.
    step_name_padding =
      names
      |> Enum.map(&String.length(to_string(&1)))
      |> Enum.max(fn -> 0 end)
      |> max(String.length("step"))
      |> Kernel.+(2)

    header =
      "  " <>
        rpad("step", step_name_padding) <>
        lpad("execs", 8) <>
        lpad("ok", 7) <>
        lpad("err", 7) <>
        lpad("steps/s", 10) <>
        lpad("min", 11) <>
        lpad("p50", 11) <>
        lpad("p95", 11) <>
        lpad("p99", 11) <>
        lpad("max", 11)

    body =
      Enum.map_join(step_rows, "\n", fn r ->
        "  " <>
          rpad(r.name, step_name_padding) <>
          lpad(Integer.to_string(r.execs), 8) <>
          lpad(Integer.to_string(r.execs - r.errors), 7) <>
          lpad(Integer.to_string(r.errors), 7) <>
          lpad(rate(r.steps_per_sec), 10) <>
          lpad(us(r.min), 11) <>
          lpad(us(r.p50), 11) <>
          lpad(us(r.p95), 11) <>
          lpad(us(r.p99), 11) <>
          lpad(us(r.max), 11)
      end)

    [
      "Scenario: #{description}",
      header,
      body,
      "  " <> String.duplicate("-", 24),
      "  #{completed} replays completed" <>
        if(cut_off > 0, do: ", #{cut_off} cut off", else: "") <>
        if(replays_per_sec, do: " (#{rate(replays_per_sec)}/sec)", else: ""),
      "  #{total_execs} step execs, error rate #{fmt_float(error_rate)}%"
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  # Elapsed run window in microseconds, from the start stamp to now. Returns 0
  # when the stamp is missing (e.g. a summary built without start_run/0).
  defp run_elapsed_us do
    case :ets.lookup(@table, :run_start_us) do
      [{:run_start_us, start_us}] -> System.monotonic_time(:microsecond) - start_us
      [] -> 0
    end
  end

  # Per-second rate over the elapsed window, or nil when the window is too small
  # to divide by (avoids a spurious huge/inf figure).
  defp per_sec(_count, elapsed_s) when elapsed_s <= 0, do: nil
  defp per_sec(count, elapsed_s), do: count / elapsed_s

  defp step_row(name, elapsed_s) do
    execs = counter({:step_count, name})
    errors = counter({:step_error, name})
    buckets = step_buckets(name)

    %{
      name: name,
      execs: execs,
      errors: errors,
      steps_per_sec: per_sec(execs, elapsed_s),
      min: Typhoon.Histogram.min_estimate(buckets),
      p50: Typhoon.Histogram.percentile(buckets, 50),
      p95: Typhoon.Histogram.percentile(buckets, 95),
      p99: Typhoon.Histogram.percentile(buckets, 99),
      max: Typhoon.Histogram.max_estimate(buckets)
    }
  end

  # Collects the histogram bucket counts for a step into a %{index => count} map.
  defp step_buckets(name) do
    :ets.match(@table, {{:step_bucket, name, :"$1"}, :"$2"})
    |> Map.new(fn [index, count] -> {index, count} end)
  end

  defp counter(key) do
    case :ets.lookup(@table, key) do
      [{^key, count}] -> count
      [] -> 0
    end
  end

  # Formats microseconds as a human-readable ms string.
  defp us(value) when value <= 0, do: "-"
  defp us(value), do: "#{fmt_float(value / 1000)}ms"

  # Formats a per-second rate, or "-" when it could not be computed.
  defp rate(nil), do: "-"
  defp rate(value), do: fmt_float(value)

  defp fmt_float(value), do: :erlang.float_to_binary(value / 1, decimals: 1)

  defp rpad(str, n), do: String.pad_trailing(to_string(str), n)
  defp lpad(str, n), do: String.pad_leading(to_string(str), n)
end
