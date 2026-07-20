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


### Sessions and step output

State flows through a scenario in two ways:

1. **Session** — a plain Elixir map for named, scenario-wide state (tokens, ids,
   config). It threads through every step and is seeded by the before hook.
2. **Step output** — the immediately previous step's return value, handed
   positionally to the next step for the common "use the last result" case.

Every step returns a `{updated_session, output}` tuple. A step function is:

- **1-arity** `fn session -> {session, output} end` when it doesn't need the
  previous step's output, or
- **2-arity** `fn session, prev_output -> {session, output} end` when it does.

```elixir
step("Login", fn session ->
  token = login(session.username)
  {Map.put(session, :token, token), token}   # stash in session AND emit as output
end)
|> step("Send Packet", fn session, token ->    # 2-arity: receives previous output
  resp = send_packet(token)
  {session, resp}                              # always return {session, output}
end)
```

- The `before_scenario` hook receives an empty session and returns the **seed
  session**. Every virtual user starts from its own copy of this map, so data
  loaded once in the hook is visible to all users. (Hooks are 1-arity
  `fn session -> session end` and return just the session.)
- Each user threads its own session through its steps, so sessions diverge per
  user during the run.
- The previous-output handoff resets to `nil` at the start of each scenario
  replay; only the session carries across replays.
- The `after_scenario` hook receives the seed session once the run is complete.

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
    before_scenario: &setup/1,
    after_scenario: &teardown/1 do
      step("Establish Connection", &test_establish_connection/1)
      |> step("Login", &test_login/2)
      |> delay(Duration.new!(second: 15))
      |> step("Send Packet", &test_send_packet/2)
  end

  def setup(session), do: Map.put(session, :endpoint, "custom://localhost:8080/api")
  def teardown(session), do: session

  # 1-arity: ignores previous output, emits the connection as output.
  def test_establish_connection(session) do
    socket = connect(session.endpoint)
    {session, socket}
  end

  def test_login(session, socket) do
    token = login(socket)
    {Map.put(session, :token, token), socket}
  end

  # 2-arity: uses the previous step's output (the token here is also in session).
  def test_send_packet(session, socket) do
    resp = send_packet(socket)
    {Map.put(session, :resp, resp), socket}
  end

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
    before_scenario: &setup/1,
    after_scenario: &teardown/1 do
      step("Establish Connection", &test_establish_connection/1)
      |> step("Login", &test_login/1)
      |> delay(Duration.new!(second: 15))
      |> step("Send Packet", &test_send_packet/2)
  end

  def setup(session), do: Map.put(session, :endpoint, "custom://localhost:8080/api")
  def teardown(session), do: session

  # test_establish_connection/1, test_login/1 and test_send_packet/2 as above,
  # each returning a {session, output} tuple.

  typhoon_run do
    ["Protocol Handshake Test"]
  end
end
```
