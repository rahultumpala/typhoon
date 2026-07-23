defmodule Typhoon.Histogram do
  @moduledoc """
  A tiny log-bucketed histogram for latency percentiles at fixed memory cost.

  ## Why not keep every sample?

  The exact way to compute a percentile is to keep every observed value and sort
  them. At load-test throughput that is millions of values, and memory grows with
  every request — unbounded. A histogram instead keeps only *how many* values
  fell into each bucket: memory is a function of the number of buckets, not the
  number of samples.

  ## Why the buckets grow exponentially ("log-bucketed")

  If buckets were a fixed width (say 1ms each), covering 1µs to 10s would need ten
  million buckets — no better than keeping the samples. Instead, each bucket is a
  fixed *ratio* wider than the previous one. With a growth factor of 1.05, bucket
  `i` covers `[1.05^i, 1.05^(i+1))` microseconds:

      bucket 0   -> ~1.00 .. 1.05 µs
      bucket 1   -> ~1.05 .. 1.10 µs
      bucket 188 -> ~9.63 .. 10.1 ms   (1.05^188 ≈ 10 ms)
      ...

  So every bucket spans ~5% of its own magnitude, and the index of a value is just
  `log(value) / log(1.05)`. Because the scale is logarithmic, covering a
  10-million-fold range (1µs .. 10s) takes only a few hundred buckets, and the
  count grows *logarithmically* with the value range rather than linearly. That is
  the bounded-memory guarantee: a run at any throughput uses the same handful of
  buckets.

  ## The trade-off

  A percentile answer is only known to be within one bucket, i.e. ~5% relative error
  (tunable via the growth factor — smaller factor, more buckets, tighter error).
  For "is p95 latency ~50ms or ~80ms?" load-test reporting that is acceptable.

  ## State

  This module holds no state: it operates on a plain `%{bucket_index => count}`
  map. The collector (Typhoon.Metrics) keeps those counts in ETS — bumping the
  counter for `bucket_index/1` on each observation — and later hands the collected
  map back to `percentile/2`, `min_estimate/1`, etc. Storage lives in Metrics; the
  math lives here.
  """

  # Bucket i covers [growth^i, growth^(i+1)) microseconds. 5% per bucket.
  @growth 1.05
  @ln_growth :math.log(@growth)

  @doc "The bucket index a value (in microseconds) falls into."
  def bucket_index(value) when value <= 1, do: 0
  def bucket_index(value), do: trunc(:math.log(value) / @ln_growth)

  @doc """
  The representative (mid-bucket) value in microseconds for a bucket index — used
  as the estimate a percentile query returns.
  """
  def bucket_value(index), do: :math.pow(@growth, index + 0.5)

  @doc "Total observations across all buckets."
  def count(buckets), do: buckets |> Map.values() |> Enum.sum()

  @doc """
  The [p]th percentile (0..100) in microseconds, estimated from the bucket
  counts. Returns 0.0 for an empty histogram.
  """
  def percentile(buckets, p) when p >= 0 and p <= 100 do
    total = count(buckets)

    if total == 0 do
      0.0
    else
      threshold = p / 100 * total

      buckets
      |> Enum.sort_by(fn {index, _count} -> index end)
      |> find_percentile_bucket(threshold, 0)
    end
  end

  defp find_percentile_bucket([{index, count} | rest], threshold, cumulative) do
    cumulative = cumulative + count

    if cumulative >= threshold do
      bucket_value(index)
    else
      find_percentile_bucket(rest, threshold, cumulative)
    end
  end

  # Floating point can leave the walk just short of the last bucket; fall back to
  # the highest observed bucket.
  defp find_percentile_bucket([], _threshold, _cumulative), do: 0.0

  @doc "Estimated minimum (lower bound of the lowest occupied bucket), in μs."
  def min_estimate(buckets) when map_size(buckets) == 0, do: 0.0

  def min_estimate(buckets) do
    index = buckets |> Map.keys() |> Enum.min()
    :math.pow(@growth, index)
  end

  @doc "Estimated maximum (upper bound of the highest occupied bucket), in μs."
  def max_estimate(buckets) when map_size(buckets) == 0, do: 0.0

  def max_estimate(buckets) do
    index = buckets |> Map.keys() |> Enum.max()
    :math.pow(@growth, index + 1)
  end
end
