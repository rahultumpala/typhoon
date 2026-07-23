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

  ETS key layout (all values are integer counters):

      {:step_count, name}                => executions
      {:step_error, name}                => failed executions
      {:step_bucket, name, bucket_index} => latency histogram count
      {:scenario_completed}              => scenario replays completed
      {:scenario_cut_off}                => replays not started (deadline)
      {:scenario_bucket, bucket_index}   => scenario-duration histogram count
      {:step_name, name}                 => 1 (set of seen step names)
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
  def summary(description) do
    if active?() do
      IO.puts(format_summary(description))
    end

    :ok
  end

  @doc false
  # Formatting is split out so it can be unit-tested without touching stdout.
  def format_summary(description) do
    names = step_names()
    step_rows = Enum.map(names, &step_row/1)

    completed = counter({:scenario_completed})
    cut_off = counter({:scenario_cut_off})
    total_execs = Enum.sum(Enum.map(step_rows, & &1.execs))
    total_errors = Enum.sum(Enum.map(step_rows, & &1.errors))
    error_rate = if total_execs > 0, do: total_errors / total_execs * 100, else: 0.0

    header =
      "  " <>
        rpad("step", 24) <>
        lpad("execs", 8) <>
        lpad("ok", 7) <>
        lpad("err", 7) <>
        lpad("min", 11) <>
        lpad("p50", 11) <>
        lpad("p95", 11) <>
        lpad("p99", 11) <>
        lpad("max", 11)

    body =
      Enum.map_join(step_rows, "\n", fn r ->
        "  " <>
          rpad(r.name, 24) <>
          lpad(Integer.to_string(r.execs), 8) <>
          lpad(Integer.to_string(r.execs - r.errors), 7) <>
          lpad(Integer.to_string(r.errors), 7) <>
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
        if(cut_off > 0, do: ", #{cut_off} cut off", else: ""),
      "  #{total_execs} step execs, error rate #{fmt_float(error_rate)}%"
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  defp step_row(name) do
    execs = counter({:step_count, name})
    errors = counter({:step_error, name})
    buckets = step_buckets(name)

    %{
      name: name,
      execs: execs,
      errors: errors,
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

  defp step_names do
    :ets.match(@table, {{:step_name, :"$1"}, :_})
    |> Enum.map(fn [name] -> name end)
    |> Enum.sort()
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

  defp fmt_float(value), do: :erlang.float_to_binary(value / 1, decimals: 1)

  defp rpad(str, n), do: String.pad_trailing(to_string(str), n)
  defp lpad(str, n), do: String.pad_leading(to_string(str), n)
end
