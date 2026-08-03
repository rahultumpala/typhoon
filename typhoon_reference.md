# Typhoon reference

Detailed reference for Typhoon's configuration keys and building blocks. For a
quick start see the [README](README.md).

## Contents

- [Components](#components)
- [Configuration](#configuration)
  - [Per-scenario config](#per-scenario-config)
- [Sessions and step output](#sessions-and-step-output)
- [Load profile (`profile`)](#load-profile-profile)
- [Usage of Datasets in Load tests](#usage-of-datasets-in-load-tests)
  - [Consuming extra entries in a step](#consuming-extra-entries-in-a-step)
- [Scenarios across modules](#scenarios-across-modules)
- [Running a load test](#running-a-load-test)

### Components

A load test is a single Elixir module that `use`s `Typhoon`. It is made of a few
building blocks:

- **`use Typhoon`** — pulls in the macros (`typhoon_config`, `scenario`, `step`,
  `delay`, `typhoon_run`, `import_scenarios`) that the rest of the module is
  written with.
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

The [Usage](README.md#usage) example shows all of these together.

### Configuration

Every load test declares its run settings in a `typhoon_config` block. The block
returns a keyword list that is built into a `%Typhoon.Config{}` struct at run
time, so the values can be computed in your module's scope (env vars, helper
functions, `Duration` terms).

| Key | Type | Default | Description |
| --- | --- | --- | --- |
| `users` | integer | `nil` | Number of virtual users to inject. Each one replays the whole scenario independently. Ignored when `profile` is set. |
| `iterations` | integer | `nil` (runs once) | How many times each user replays the scenario. Mutually exclusive with `test_duration`. |
| `test_duration` | `Duration` | `nil` | Keep replaying until this wall clock window elapses. Takes precedence over `iterations`. |
| `ramp_up_duration` | `Duration` | `0s` | Window over which `users` are injected, spread evenly. `0` births every user at once. |
| `profile` | list of phase tuples | `nil` | Multi-phase concurrency shaping. Supersedes `users` / `ramp_up_duration` / `test_duration`. See [Load profile](#load-profile-profile). |
| `dataset` | `{mode, path}` or `{mode, path, format}` | `nil` | Feed one entry per replay into `session.dataset_entry`. See [Datasets](#usage-of-datasets-in-load-tests). |
| `final_step_aggregation` | `{true, table_name}` | `nil` | Store every replay's final step output in a named ETS table under the key `:final_results`, so `after_scenario` can read it. |

`Duration` is Elixir's built-in `Duration` struct — `Duration.new!(minute: 2)`,
`Duration.new!(second: 30)`, `Duration.new!(microsecond: {50_000, 6})` for
sub-second values.

Three keys control how long a user replays, in order of precedence: `profile`,
then `test_duration`, then `iterations`. A `:fixed` dataset is a fourth case: with
none of the three set, the dataset's size decides the total replay count. If
nothing is set, each user replays once.

`ramp_down_duration` and `parallel` exist on the config struct but do not yet
affect a run. Ramp down is expressed today through a
[load profile](#load-profile-profile) `{:ramp_down, target, duration}` phase;
scenarios currently always run sequentially.

#### Per-scenario config

`typhoon_config` also takes a scenario description, which overrides the global
config for just that scenario:

```elixir
  # global: applies to any scenario without its own block
  typhoon_config do
    [users: 50, iterations: 10]
  end

  # only for the "Bulk import" scenario
  typhoon_config "Bulk import" do
    [users: 5, dataset: {:fixed, "priv/orders.jsonl", &parse_jsonl/1}]
  end
```

A scenario-specific block replaces the global one entirely for that scenario — the
two are not merged, so repeat any keys you still want. Scenarios without a
matching block fall back to the global block.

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

- The `before_scenario` hook receives a session holding only `user_pid` and
  returns the **seed session**. Every virtual user starts from its own copy of
  this map, so data loaded once in the hook is visible to all users. (Hooks are
  1-arity `fn session -> session end` and return just the session.)
- Each user threads its own session through its steps, so sessions diverge per
  user during the run.
- The previous-output handoff resets to `nil` at the start of each scenario
  replay; only the session carries across replays.
- The `after_scenario` hook receives the seed session once the run is complete.
- Transferring Socket Ownership
  - The session map contains a default member `user_pid` which is the pid of the virtual user process. All the steps defined in a scenario run in their own isolated ephemeral processes and are linked to the virtual user process. You can transfer socket ownership to this virtual user for all sockets created within a `step`.
- `final_step_aggregation` - stores the return value of the final step in an ets table, allowing the `after_scenario` hook to access the values and perform any actions on the output. [See example](test/load_test/load_test_with_final_step_aggregation.exs).
- Stopping a user early — a step can return the bare atom `:terminate_user`
  instead of a `{session, output}` tuple. The rest of the scenario is skipped and
  the virtual user retires without starting another replay, which is useful when a
  precondition fails and further work would be meaningless. The step is recorded
  as an error. Users are never killed from the outside; this is the only way a
  step stops its own user.

```elixir
step("Login", fn session ->
  case login(session.username) do
    {:ok, token} -> {Map.put(session, :token, token), token}
    {:error, _} -> :terminate_user
  end
end, 1)
```

### Load profile (`profile`)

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
performs, so an unset `iterations` is superseded (the same way `profile` supersedes
it): 50 users against a 10,000-entry dataset perform 10,000 replays total. Setting
`iterations` explicitly caps the run instead. Each replay
claims its entry with a single atomic increment, so no two users can ever receive
the same entry, and a user that finds the data exhausted retires after its
current replay. If `users` exceeds the dataset size, the
surplus users find it exhausted and exit immediately.

The entire dataset is parsed once, before injection, and stored in memory using
the read-optimized `persistent_term` storage (available from OTP 24 onwards).
Fetching an entry takes constant time and makes zero copies, keeping the load test
harness as efficient as possible.

#### Consuming extra entries in a step

When one replay needs a batch rather than a single entry, use a `dataset_consume`
step. It claims `count` further entries and stores them in the session under the
given key. It starts a chain like `step/3`, or chains onto a previous step like
`step/4`:

```elixir
  scenario "Bulk import" do
    dataset_consume(100, :batch)
    |> step("Upload batch", &upload/1, 1)
  end

  def upload(session) do
    {session, post_bulk(session.batch)}   # session.batch is a 100-entry list
  end
```

Consumed entries come from the same cursor as `:dataset_entry`, so they are never
handed to another user. If the data runs out mid-batch the step is recorded as an
error and the session key is set to `[]` — check for the empty list before using
it. The step passes the previous step's output through unchanged.

### Scenarios across modules

Scenarios can live in other files and be run from one entry-point module. Use
`import_scenarios/2` to load the file at compile time, then reference the
scenario as a `{module, description}` tuple in `typhoon_run`:

```elixir
defmodule Suite do
  use Typhoon

  # path is relative to this file's directory
  import_scenarios(CheckoutTest, "checkout_test.exs")
  import_scenarios(SearchTest, "search_test.exs")

  typhoon_config do
    [users: 50, iterations: 10]
  end

  # override just for the imported checkout scenario
  typhoon_config "Checkout flow" do
    [users: 5, iterations: 1]
  end

  typhoon_run do
    [
      {CheckoutTest, "Checkout flow"},
      {SearchTest, "Search"},
      "Local scenario"
    ]
  end
end
```

- A plain string runs a scenario defined in the current module; a
  `{module, description}` tuple runs one defined elsewhere.
- Config always comes from the module that calls `typhoon_run`, not from the
  module the scenario lives in — so the imported module's own `typhoon_config` is
  ignored, and the entry-point module decides the load for every scenario it runs,
  whether globally or [per scenario](#per-scenario-config).
- Scenarios run sequentially, in list order. Each gets its own metrics table,
  dataset and summary.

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
