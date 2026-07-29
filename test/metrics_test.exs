defmodule Typhoon.MetricsTest do
  # Not async: the metrics table is a single named ETS table shared per run.
  use ExUnit.Case

  alias Typhoon.Histogram
  alias Typhoon.Metrics

  describe "Histogram" do
    test "percentiles of a uniform 1..1000 sample land near the true value" do
      buckets =
        Enum.reduce(1..1000, %{}, fn v, acc ->
          # values in microseconds
          index = Histogram.bucket_index(v * 1000)
          Map.update(acc, index, 1, &(&1 + 1))
        end)

      assert Histogram.count(buckets) == 1000

      # p50 of 1..1000 is ~500ms; allow the bucket's ~5% relative error + margin.
      p50_ms = Histogram.percentile(buckets, 50) / 1000
      assert_in_delta p50_ms, 500, 50

      p99_ms = Histogram.percentile(buckets, 99) / 1000
      assert_in_delta p99_ms, 990, 60
    end

    test "empty histogram returns zeros" do
      assert Histogram.count(%{}) == 0
      assert Histogram.percentile(%{}, 95) == 0.0
      assert Histogram.min_estimate(%{}) == 0.0
      assert Histogram.max_estimate(%{}) == 0.0
    end

    test "min and max estimates bracket the observed values" do
      buckets =
        [50, 5_000, 500_000]
        |> Enum.reduce(%{}, fn v, acc ->
          Map.update(acc, Histogram.bucket_index(v), 1, &(&1 + 1))
        end)

      assert Histogram.min_estimate(buckets) <= 50
      assert Histogram.max_estimate(buckets) >= 500_000
    end
  end

  describe "collector" do
    setup do
      Metrics.start_run()
      on_exit(&Metrics.stop_run/0)
      :ok
    end

    test "record_step accumulates counts, errors and latency per step name" do
      Metrics.record_step("login", 10_000, :ok)
      Metrics.record_step("login", 12_000, :ok)
      Metrics.record_step("login", 11_000, :error)

      summary = Metrics.format_summary("test", ["login"])

      assert summary =~ "login"
      # 3 execs, 1 error -> error rate 33.3%
      assert summary =~ "3 step execs, error rate 33.3%"
    end

    test "record_scenario tracks completed and cut-off replays" do
      Metrics.record_scenario(100_000, :completed)
      Metrics.record_scenario(120_000, :completed)
      Metrics.record_scenario(0, :cut_off)

      summary = Metrics.format_summary("test", [])

      assert summary =~ "2 replays completed"
      assert summary =~ "1 cut off"
    end

    test "summary derives per-step steps/sec and replays/sec over the run window" do
      Metrics.record_step("login", 10_000, :ok)
      Metrics.record_step("login", 12_000, :ok)
      Metrics.record_scenario(100_000, :completed)

      summary = Metrics.format_summary("test", ["login"])

      # A non-empty run window yields a real rate, not the "-" placeholder, in
      # both the per-step column and the scenario replays line.
      assert summary =~ "steps/s"
      assert summary =~ ~r/1 replays completed \(\d/
      refute summary =~ ~r/login.* -/
    end

    test "recording is a no-op when no run is active" do
      Metrics.stop_run()

      # Should not raise even though the table is gone.
      assert Metrics.record_step("x", 1000, :ok) == :ok
      assert Metrics.record_scenario(1000, :completed) == :ok
      assert Metrics.summary("test", []) == :ok
    end
  end
end
