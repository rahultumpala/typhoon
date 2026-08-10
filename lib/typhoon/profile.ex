defmodule Typhoon.Profile do
  @moduledoc """
  Compiles a load profile — an ordered list of phases — into concrete per-user
  injection specs for the closed (concurrent virtual users) model.

  A phase describes how the *target concurrency* (how many users run at once)
  changes over a duration. Phases chain: each starts from the level the previous
  one left off at, beginning at 0.

      {:ramp_up, target, duration}    # move from current level up to target
      {:ramp_down, target, duration}  # move from current level down to target
      {:spike, target, duration}      # move to target (typically a fast jump up)
      {:hold, duration}               # stay at the current level

  `:ramp_up`, `:ramp_down` and `:spike` are the same primitive — "move to
  `target` over `duration`"; the name documents intent and the direction is
  inferred from the current level. `:ramp_down` takes an explicit target, so you
  can ramp down *to* any level, not only 0.

  Example — load, hold, spike, hold, ramp down to a floor of 100:

      [
        {:ramp_up, 100, Duration.new!(minute: 2)},
        {:hold, Duration.new!(minute: 5)},
        {:spike, 500, Duration.new!(second: 30)},
        {:hold, Duration.new!(minute: 1)},
        {:ramp_down, 100, Duration.new!(minute: 2)}
      ]

  ## How it compiles

  The phases form a piecewise-linear target curve `target(t)`. For the closed
  model, concurrency slot `k` (k = 1, 2, 3, …) is occupied whenever
  `target(t) >= k`. Using a midpoint threshold `k - 0.5`, each slot is born when
  the curve rises through its threshold and retires when the curve falls back
  through it. Births and deaths are paired (LIFO) into `{birth_ms, death_ms}`
  specs, both offsets measured from the start of injection.

  Retirement is by design never a kill: a spec's `death_ms` becomes the user's
  deadline, and — consistent with the rest of Typhoon — a replay already in
  progress at the deadline runs to completion.
  """

  @doc """
  Compiles a phase list into a list of `%{birth_ms: ms, death_ms: ms}` specs,
  one per virtual user, sorted by birth time. `death_ms` is `:end` for users
  that are still running when the profile finishes (its offset is `total_ms`).
  """
  def compile(phases) when is_list(phases) do
    segments = to_segments(phases)
    total_ms = Enum.reduce(segments, 0, fn seg, acc -> acc + seg.duration_ms end)

    segments
    |> crossing_events()
    |> Enum.sort_by(fn {time, kind} -> {time, kind_order(kind)} end)
    |> pair_events(total_ms)
    |> Enum.sort_by(& &1.birth_ms)
  end

  @doc """
  The total wall-clock duration of a profile in milliseconds.
  """
  def total_duration_ms(phases) when is_list(phases) do
    phases |> to_segments() |> Enum.reduce(0, fn seg, acc -> acc + seg.duration_ms end)
  end

  # Normalizes phases into absolute-time linear segments:
  #   %{from: level, to: level, start_ms: offset, end_ms: offset, duration_ms: ms}
  # Levels start at 0; each phase begins where the previous one ended.
  # Level = number of concurrent virtual users
  defp to_segments(phases) do
    {segments, _level, _clock} =
      Enum.reduce(phases, {[], 0, 0}, fn phase, {acc, level, clock} ->
        {to, duration_ms} = phase_target(phase, level)

        segment = %{
          from: level,
          to: to,
          start_ms: clock,
          end_ms: clock + duration_ms,
          duration_ms: duration_ms
        }

        {[segment | acc], to, clock + duration_ms}
      end)

    Enum.reverse(segments)
  end

  # Returns {end_level, duration_ms} for a phase given the current level.
  defp phase_target({:hold, duration}, level), do: {level, to_ms(duration)}
  defp phase_target({:ramp_up, target, duration}, _level), do: {target, to_ms(duration)}
  defp phase_target({:ramp_down, target, duration}, _level), do: {target, to_ms(duration)}
  defp phase_target({:spike, target, duration}, _level), do: {target, to_ms(duration)}

  defp to_ms(duration = %Duration{}), do: Kernel.to_timeout(duration)
  defp to_ms(ms) when is_integer(ms) and ms >= 0, do: ms

  # Emits {time_ms, :birth | :death} events for every threshold the curve
  # crosses. Slot k has threshold k - 0.5; a rising segment from `from` to `to`
  # gives births for k in (from+1)..to, a falling segment gives deaths for k in
  # (to+1)..from. Holds (from == to) cross nothing.
  defp crossing_events(segments) do
    Enum.flat_map(segments, fn seg -> segment_events(seg) end)
  end

  defp segment_events(%{from: from, to: to}) when from == to, do: []

  defp segment_events(seg = %{from: from, to: to}) when to > from do
    for k <- (from + 1)..to do
      {crossing_time(seg, k), :birth}
    end
  end

  defp segment_events(seg = %{from: from, to: to}) when to < from do
    for k <- (to + 1)..from do
      {crossing_time(seg, k), :death}
    end
  end

  # Time (ms offset) at which the segment crosses slot k's threshold (k - 0.5).
  # A zero-duration segment crosses instantaneously at its start.
  defp crossing_time(%{start_ms: start_ms, duration_ms: 0}, _k), do: start_ms

  defp crossing_time(%{from: from, to: to, start_ms: start_ms, duration_ms: duration_ms}, k) do
    threshold = k - 0.5
    fraction = (threshold - from) / (to - from)
    round(start_ms + fraction * duration_ms)
  end

  # Births are ordered before deaths at the same instant so a momentary peak is
  # never mistaken for a user retiring before it was born.
  defp kind_order(:birth), do: 0
  defp kind_order(:death), do: 1

  # Pairs births with deaths using a LIFO stack: when load drops, the most
  # recently started user is the one that retires. Births left unpaired at the
  # end run until the profile finishes (death_ms = total_ms).
  defp pair_events(events, total_ms) do
    # right array is the stack that contains ONLY birth events
    # left is the pairing.
    {specs, stack} =
      Enum.reduce(events, {[], []}, fn
        {time, :birth}, {specs, stack} ->
          {specs, [time | stack]}

        {time, :death}, {specs, [birth | rest]} ->
          {[%{birth_ms: birth, death_ms: time} | specs], rest}

        {_time, :death}, {specs, []} ->
          {specs, []}
      end)

    still_running = Enum.map(stack, fn birth -> %{birth_ms: birth, death_ms: total_ms} end)
    specs ++ still_running
  end
end
