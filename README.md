# typhoon

[![CI](https://github.com/rahultumpala/typhoon/actions/workflows/ci.yml/badge.svg)](https://github.com/rahultumpala/typhoon/actions/workflows/ci.yml)

A protocol-agnostic load testing framework in Elixir.

Typhoon load tests anything you can call from Elixir — HTTP services, custom TCP
protocols, proprietary binary wire formats, message brokers, databases. You
supply the client that speaks your protocol; Typhoon drives the load around it —
spawning concurrent virtual users, ramping and shaping load over time, replaying
scenarios, and capturing per-step latency and throughput metrics.

## Contents

- [Installation](#installation)
- [Features](#features)
- [Components](#components)
- [Sessions and step output](#sessions-and-step-output)
- [Usage](#usage)
  - [Count based (`iterations`)](#count-based-iterations)
  - [Duration based (`test_duration`)](#duration-based-test_duration)
  - [Load profile (`profile`)](#load-profile-profile)
- [Usage of Datasets in Load tests](#usage-of-datasets-in-load-tests)
- [Running a load test](#running-a-load-test)

### Installation

Typhoon is not yet published to Hex, so add it as a Git dependency in your
`mix.exs`:

```elixir
def deps do
  [
    {:typhoon, git: "https://github.com/rahultumpala/typhoon.git"}
  ]
end
```

Pin to a specific tag, branch, or commit for reproducible builds:

```elixir
def deps do
  [
    # a tag
    {:typhoon, git: "https://github.com/rahultumpala/typhoon.git", tag: "v0.1.0"},
    # or a branch
    {:typhoon, git: "https://github.com/rahultumpala/typhoon.git", branch: "main"},
    # or a commit
    {:typhoon, git: "https://github.com/rahultumpala/typhoon.git", ref: "a1b2c3d"}
  ]
end
```

Then fetch it:

```sh
mix deps.get
```

### Features

A load test is one or more scenarios, each replayed concurrently by a pool of
virtual users.

Implemented:
- Virtual users with ramp up over a configurable duration
- Test duration: users replay until a wall-clock deadline
- Load profiles: multi-phase concurrency shaping (ramp up / hold / spike /
  ramp down, in any order and to any level)
- Scenarios of ordered, isolated steps with delays between them
- Per-user sessions, seeded once and threaded through every step
- Previous step's output passed to the next step
- `before_scenario` / `after_scenario` hooks with session access
- Replay a single step N times
- Replay a scenario N times or for a fixed duration (mutually exclusive)
- Per-step and per-scenario metrics with latency percentiles, throughput
  (steps/sec), error rate, and an end-of-run summary
- Datasets (fixed and circular) feeding one entry per replay

Planned (see `road-map.md`):
- Run-time config overrides (users/duration/ramp via CLI flags)
- Supervision tree for crash-resilient runs
- Metrics streaming (Telemetry events and Prometheus export) and thresholds


### Components

A load test is a single Elixir module that `use`s `Typhoon`. It is made of a few
building blocks:

- **`use Typhoon`** — pulls in the macros (`typhoon_config`, `scenario`, `step`,
  `delay`, `typhoon_run`) that the rest of the module is written with.
- **`typhoon_config`** — the run settings: how many virtual users, how long or
  how many times each replays, and how load ramps or is shaped over time
  (`profile`).
- **`scenario`** — a named sequence of steps that each virtual user replays end
  to end. A scenario can declare `before_scenario` / `after_scenario` hooks for
  one-time setup and teardown.
- **`step`** — one unit of work inside a scenario: an Elixir function that calls
  your client. Each step is named, timed, and reported on individually. A step
  can be repeated N times.
- **`delay`** — a fixed pause between steps (think time). Delays are not measured.
- **Session & step output** — the state that flows through a scenario: a
  scenario-wide `session` map plus the previous step's return value (see below).
- **`dataset`** (optional) — a file of entries, one handed to each replay via
  `session.dataset_entry`, so users work on distinct input.
- **`typhoon_run`** — lists which scenarios to run, and generates the
  `run_load_test/0` entry point the Mix task invokes.

The [Usage](#usage) example below shows all of these together.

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
end, 1)
|> step("Send Packet", fn session, token ->    # 2-arity: receives previous output
  resp = send_packet(token)
  {session, resp}                              # always return {session, output}
end, 1)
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
- Transferring Socket Ownership
  - The session map contains a default member `user_pid` which is the pid of the virtual user process. All the steps defined in a scenario run in their own isolated ephemeral processes and are linked to the virtual user process. You can transfer socket ownership to this virtual user for all sockets created within a `step`.
- `final_step_aggregation` - stores the return value of the final step in an ets table, allowing the `after_scenario` hook to access the values and perform any actions on the output. [See example](test/load_test/load_test_with_final_step_aggregation.exs).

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
      users: 100,
      iterations: 50,
      ramp_up_duration: Duration.new!(minute: 2),
      ramp_down_duration: Duration.new!(minute: 2)
    ]
  end

  scenario "Protocol Handshake Test",
    before_scenario: &setup/1,
    after_scenario: &teardown/1 do
      step("Establish Connection", &test_establish_connection/1, 1)
      |> step("Login", &test_login/2, 1)
      |> delay(Duration.new!(second: 15))
      |> step("Send Packet", &test_send_packet/2, 1)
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

The scenario, hooks, steps and `typhoon_run` are the same as above; only the
config differs — swap `iterations` for `test_duration`:

```elixir
  typhoon_config do
    [
      users: 100,
      test_duration: Duration.new!(minute: 30),
      ramp_up_duration: Duration.new!(minute: 2),
      ramp_down_duration: Duration.new!(minute: 2)
    ]
  end
```

#### Load profile (`profile`)

For more than a single ramp up, set a `profile`: an ordered list of phases that
shape *concurrency* (how many virtual users run at once) over time. A profile
supersedes `users` / `ramp_up_duration` / `test_duration`.

Each phase moves the concurrency level, chaining from where the previous phase
left off (starting at 0):

- `{:ramp_up, target, duration}` — move up to `target` over `duration`
- `{:ramp_down, target, duration}` — move down to `target` (any level, not just 0)
- `{:spike, target, duration}` — move to `target` (typically a fast jump up)
- `{:hold, duration}` — stay at the current level

```elixir
  typhoon_config do
    [
      profile: [
        {:ramp_up, 100, Duration.new!(minute: 2)},   # 0 -> 100 users
        {:hold, Duration.new!(minute: 5)},           # hold 100
        {:spike, 500, Duration.new!(second: 30)},    # jump to 500
        {:hold, Duration.new!(minute: 1)},           # hold 500
        {:ramp_down, 100, Duration.new!(minute: 2)}  # 500 -> 100
      ]
    ]
  end
```

While the profile holds or ramps, each active user replays the scenario
continuously. Ramping down never kills a user: it lowers the target, and the
most recently started users self-retire after their current replay finishes — so
a replay in progress always runs to completion (same rule as `test_duration`).

### Usage of Datasets in Load tests

Typhoon allows usage of datasets in 2 formats, Fixed datasets and Circular datasets.
- Fixed datasets are to be used when you want to run the entire dataset ONLY ONCE against your service
  using your load test setup. This eliminates the neccessity of writing another harness with the sole purpose
  of evaluating the dataset.
- Circular Datasets, as the name suggests, cycle through the dataset feeding the entries to each virtual user, as long as the test runs.

A dataset is declared in `typhoon_config` as `{mode, path}` or `{mode, path, format}`:

```elixir
  typhoon_config do
    [
      users: 50,
      dataset: {:fixed, "priv/users.csv", :csv}
    ]
  end
```

Built-in formats — the third element defaults to `:lines`:

- `:lines` — one entry per line, blank lines skipped
- `:csv` — one entry per line, split on commas into trimmed fields
- `:json_array` — the file holds a JSON array; each element is one entry
- a 1-arity function — receives the **file path** and must return the entries as a
  list. The parser owns the whole file, so any format works.

Code examples here, JSONL (one JSON object per line) and a CSV whose header row must be dropped:

```elixir
  dataset: {:circular, "priv/orders.jsonl", &parse_jsonl/1}

  def parse_jsonl(path) do
    path |> File.stream!() |> Enum.map(&JSON.decode!/1)
  end

  dataset: {:fixed, "priv/users.csv", &parse_csv/1}

  def parse_csv(path) do
    path
    |> File.stream!()
    |> Stream.drop(1)
    |> Enum.map(fn line -> line |> String.trim() |> String.split(",") end)
  end
```

A parser that returns anything other than a list raises at load time, before any
user is injected.

Typhoon claims one entry per scenario replay and puts it in the session as
`:dataset_entry`, so a step reads it like any other session data:

```elixir
def place_order(session) do
  [user_id, sku] = session.dataset_entry
  {session, submit_order(user_id, sku)}
end
```

**How many users run, and how "only once" is guaranteed:**  
  
Dataset size does not change concurrency — `users` (or `profile`) still decides how many virtual users
run. In `:fixed` mode the dataset size decides *how many replays* the run
performs, so `iterations` is superseded (the same way `profile` supersedes it):
50 users against a 10,000-entry dataset perform 10,000 replays total. Each replay
claims its entry with a single atomic increment, so no two users can ever receive
the same entry, and a user that finds the data exhausted retires after its
current replay. If `users` exceeds the dataset size, the
surplus users find it exhausted and exit immediately.

The entire dataset is parsed once, before injection, and stored in memory using
the read-optimized `persistent_term` storage (available from OTP 24 onwards).
Fetching an entry takes constant time and makes zero copies, keeping the load test
harness as efficient as possible.

### Running a load test

Save the load test in a script file (`.exs`) and run it with the `typhoon.run`
Mix task:

```sh
mix typhoon.run path/to/load_test.exs
```

The file must define a module that `use`s `Typhoon` and calls `typhoon_run`,
which generates a `run_load_test/0` function. The task compiles the file, finds
the module(s) that define `run_load_test/0`, and invokes each one.

The task loads code paths but does **not** start the surrounding application, so
load test files can live inside the repo of the service being tested without
Typhoon booting that service.
