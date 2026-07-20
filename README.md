# typhoon
A Load testing framework in Elixir

### Features

1. Basic Feature set
	1. Virtual users
	2. Ramp up duration
	3. Ramp down duration
	4. Test Duration
2. Dataset execution
	1. Fixed dataset 
	2. Circular dataset
3. Scenario based testing
	1. Hooks
		1. Before scenario
		2. After scenario
	2. Steps
		1. Supports executing custom code in the scenario and provide logical isolation
		2. Delays between steps
	3. Replay
		1. Replay prev step in scenario N times
		2. Replay prev K steps in scenario N times
		3. Replay whole scenario
			1. N times
			2. Or for a fixed duration
4. Metrics
	1. Emit Telemetry events
	2. Export Prometheus metrics


### Usage

Each virtual user replays the whole scenario. How many times a user replays is
controlled by two **mutually exclusive** config keys — set exactly one:

- `iterations` — replay the scenario a fixed number of times, then stop (count based).
- `test_duration` — keep replaying the scenario until the duration elapses (time based).
  A replay already in progress always runs to completion, so a run may exceed
  `test_duration` by at most one replay. When `test_duration` is set, `iterations`
  is ignored.

#### Count based (`iterations`)

```elixir
defmodule CountLoadTest do
  use Typhoon

  typhoon_config do
    [
      :users => 100,
      :iterations => 50,
      :ramp_up_duration => Duration.new!(minute: 2),
      :ramp_down_duration => Duration.new!(minute: 2)
    ]
  end

  scenario "Protocol Handshake Test",
    before_scenario: &setup/0,
    after_scenario: &teardown/0 do
      step("Establish Connection", &test_establish_connection/0)
      |> step("Login", &test_login/1)
      |> delay(Duration.new!(second: 15))
      |> step("Send Packet", &test_send_packet/1)
  end

  def setup, do: IO.puts("warming up...")
  def teardown, do: IO.puts("draining connections...")

  typhoon_run do
    ["Protocol Handshake Test"]
  end
end
```

#### Duration based (`test_duration`)

```elixir
defmodule DurationLoadTest do
  use Typhoon

  typhoon_config do
    [
      :users => 100,
      :test_duration => Duration.new!(minute: 30),
      :ramp_up_duration => Duration.new!(minute: 2),
      :ramp_down_duration => Duration.new!(minute: 2)
    ]
  end

  scenario "Protocol Handshake Test",
    before_scenario: &setup/0,
    after_scenario: &teardown/0 do
      step("Establish Connection", &test_establish_connection/0)
      |> step("Login", &test_login/1)
      |> delay(Duration.new!(second: 15))
      |> step("Send Packet", &test_send_packet/1)
  end

  def setup, do: IO.puts("warming up...")
  def teardown, do: IO.puts("draining connections...")

  typhoon_run do
    ["Protocol Handshake Test"]
  end
end
```
