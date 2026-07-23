defmodule Typhoon.ProfileTest do
  use ExUnit.Case, async: true

  alias Typhoon.Profile

  # Uses integer millisecond durations directly (Profile accepts either a
  # Duration or a non-negative integer of milliseconds) to keep the expected
  # crossing times easy to read.

  test "total_duration_ms sums every phase" do
    phases = [
      {:ramp_up, 10, 1000},
      {:hold, 2000},
      {:ramp_down, 0, 500}
    ]

    assert Profile.total_duration_ms(phases) == 3500
  end

  test "ramp up to N produces N users, born at midpoint crossings" do
    # 4 users ramped up over 4000ms -> thresholds 0.5,1.5,2.5,3.5 -> births at
    # 500,1500,2500,3500. No phase drops the level, so all live to the end.
    specs = Profile.compile([{:ramp_up, 4, 4000}])

    assert length(specs) == 4
    assert Enum.map(specs, & &1.birth_ms) == [500, 1500, 2500, 3500]
    assert Enum.all?(specs, &(&1.death_ms == 4000))
  end

  test "hold keeps the level flat and spawns no new users" do
    specs = Profile.compile([{:ramp_up, 2, 2000}, {:hold, 5000}])

    assert length(specs) == 2
    # Births during ramp up; both survive the hold to the profile end (7000ms).
    assert Enum.map(specs, & &1.birth_ms) == [500, 1500]
    assert Enum.all?(specs, &(&1.death_ms == 7000))
  end

  test "ramp down retires the most recently started users (LIFO)" do
    # Up to 3 over 3000ms, then down to 1 over 2000ms (total 5000ms).
    # Down segment 3->1 crosses thresholds 2.5 and 1.5 -> deaths at 3500,4500.
    # LIFO: the last-born users (birth 2500, 1500) retire; birth 500 survives.
    specs = Profile.compile([{:ramp_up, 3, 3000}, {:ramp_down, 1, 2000}])

    assert length(specs) == 3

    by_birth = Enum.sort_by(specs, & &1.birth_ms)
    assert Enum.map(by_birth, & &1.birth_ms) == [500, 1500, 2500]
    # birth 2500 dies first (3500), birth 1500 next (4500), birth 500 survives.
    assert Enum.map(by_birth, & &1.death_ms) == [5000, 4500, 3500]
  end

  test "ramp down to a non-zero floor leaves that many users running to the end" do
    specs = Profile.compile([{:ramp_up, 5, 1000}, {:ramp_down, 2, 1000}])

    survivors = Enum.filter(specs, &(&1.death_ms == 2000))
    assert length(survivors) == 2
  end

  test "spike is a fast move up and adds users on top of the current level" do
    # Hold-free: ramp to 2, then spike to 5. Spike segment 2->5 over 1000ms
    # crosses 2.5,3.5,4.5 -> births at start+ (fractions). Total 5 users.
    specs = Profile.compile([{:ramp_up, 2, 2000}, {:spike, 5, 1000}])

    assert length(specs) == 5
    # The two ramp-up users, then three spike users born after 2000ms.
    spike_users = Enum.filter(specs, &(&1.birth_ms >= 2000))
    assert length(spike_users) == 3
  end

  test "a full load/hold/spike/hold/ramp-down profile compiles to peak users" do
    phases = [
      {:ramp_up, 100, 2000},
      {:hold, 5000},
      {:spike, 500, 500},
      {:hold, 1000},
      {:ramp_down, 100, 2000}
    ]

    specs = Profile.compile(phases)

    # Peak concurrency is 500, so 500 users are created over the run.
    assert length(specs) == 500
    # Ramp down to 100 (not 0) means 100 users survive to the end.
    total = Profile.total_duration_ms(phases)
    survivors = Enum.filter(specs, &(&1.death_ms == total))
    assert length(survivors) == 100
    # Specs come out sorted by birth time.
    assert specs == Enum.sort_by(specs, & &1.birth_ms)
  end

  test "an instantaneous (zero-duration) spike births users at the segment start" do
    specs = Profile.compile([{:ramp_up, 1, 1000}, {:spike, 3, 0}, {:hold, 1000}])

    assert length(specs) == 3
    spike_users = Enum.filter(specs, &(&1.birth_ms == 1000))
    assert length(spike_users) == 2
  end
end
