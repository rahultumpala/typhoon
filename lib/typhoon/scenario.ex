defmodule Typhoon.Scenario do
  alias Typhoon.Helper
  require Logger
  defstruct [:steps, :config, :before_scenario, :after_scenario]

  # `scenario "desc" do ... end` parses as arity-2, with the block inside opts.
  defmacro scenario(description, opts) do
    {block, opts} = Keyword.pop!(opts, :do)
    build_scenario(description, opts, block)
  end

  # `scenario "desc", before_scenario: f, ... do ... end` parses as arity-3:
  # Elixir passes the keyword opts and the do-block as separate arguments.
  defmacro scenario(description, opts, do: block) do
    build_scenario(description, opts, block)
  end

  defp build_scenario(description, opts, block) do
    before_hook = Keyword.get(opts, :before_scenario)
    after_hook = Keyword.get(opts, :after_scenario)

    # Splice the block's AST into the generated function rather than evaluating
    # it here: the block calls step/delay, which are only imported into the user
    # module's scope, not into this macro's compile-time environment.
    quote do
      def add_final_aggregation_step(steps, config = %Typhoon.Config{}) do
        case config.final_step_aggregation do
          {true, table_name} when is_atom(table_name) ->
            steps ++ [build_final_storage_step(table_name)]

          _ ->
            steps
        end
      end

      def run_scenario(unquote(description), config = %Typhoon.Config{}) do
        scn_steps = unquote(block) |> List.flatten() |> add_final_aggregation_step(config)

        # invoke to_string and concat ourput. second arg is acc and first arg is step term.
        printable_steps_info = Enum.reduce(scn_steps, "", &(&2 <> to_string(&1)))

        before_hook = unquote(before_hook)
        after_hook = unquote(after_hook)
        description = unquote(description)

        IO.puts("""
        ----- Test Information :
        Scenario: #{description}
        Config:
        #{config}
        Steps:
          #{printable_steps_info}
        Before Scenario hook: #{before_hook |> Helper.convert_function_to_name()}
        After Scenario hook: #{after_hook |> Helper.convert_function_to_name()}
        """)

        case config.dry_run do
          true ->
            execute_scenario_dry_run(
              scn_steps,
              config,
              before_hook,
              after_hook,
              description
            )

          false ->
            execute_scenario(
              scn_steps,
              config,
              before_hook,
              after_hook,
              description
            )
        end
      end
    end
  end

  @doc """
    Runs a scenario end to end for the given config:
      1. invokes [before_hook] with an empty session; its return value is the
         seed session shared by every user (each user gets its own copy),
      2. injects users (with ramp up) and waits for every user to finish,
      3. invokes [after_hook] with the seed session once the run is complete.

    Hooks and steps are all 1-arity functions of the shape `fn session -> session end`.
    A nil hook is a no-op that passes the session through unchanged.
  """
  def execute_scenario(
        scn_steps,
        config = %Typhoon.Config{},
        before_hook,
        after_hook,
        scn_description \\ "scenario"
      ) do
    IO.inspect({"Running the task '#{scn_description}' with steps:", scn_steps})

    # Fresh metrics table for this run; every user process records into it.
    Typhoon.Metrics.start_run()

    # Parse the dataset (if any) before injection
    Typhoon.Dataset.load(config.dataset)

    # Data loaded here is visible to every user's steps via the session.
    # [orch_pid] is the orchestrator process pid
    # It can be used to transfer socket ownership as the socket created
    # in ephemeral tasks are closed when the process terminates after
    # completing the step
    seed_session = run_hook(before_hook, %{:user_pid => self()})

    # The test may run for at most [test_duration], measured from when injection
    # begins. A nil test_duration means no limit (wait for users indefinitely).
    deadline = test_deadline(config.test_duration)

    user_pids = inject_all_users(config, scn_steps, seed_session, deadline)

    await_users(user_pids)

    result = run_hook(after_hook, seed_session)

    # Print the collected metrics, then tear the table down.
    Typhoon.Metrics.summary(scn_description, scn_steps)
    Typhoon.Metrics.stop_run()
    Typhoon.Dataset.unload()

    result
  end

  def execute_scenario_dry_run(
        _scn_steps,
        _config = %Typhoon.Config{},
        _before_hook,
        _after_hook,
        _scn_description \\ "scenario"
      ) do
    IO.puts("Load test started in DRY_RUN mode. Steps will not be executed.")
  end

  # Injects every virtual user and returns their pids. Both injection modes —
  # the multi-phase [profile] and the simpler non-profile users/ramp_up model —
  # compile down to the same birth-sorted specs and share one batched,
  # absolute-clock scheduler (see build_injection_specs/3 and
  # run_injection_ticks/5).
  defp inject_all_users(config = %Typhoon.Config{}, scn_steps, seed_session, deadline) do
    start = System.monotonic_time(:millisecond)
    specs = build_injection_specs(config, deadline, start)
    run_injection_ticks(specs, scn_steps, seed_session, start, [])
  end

  # Returns a monotonic time (ms) by which the test must end, or :infinity when
  # no test_duration is configured.
  defp test_deadline(nil), do: :infinity

  defp test_deadline(duration = %Duration{}) do
    System.monotonic_time(:millisecond) + Kernel.to_timeout(duration)
  end

  @doc """
    Invokes a scenario hook with the current session. Accepts a 1-arity function
    (returning the updated session) or nil (passes the session through unchanged).
  """
  def run_hook(nil, session), do: session

  def run_hook(hook, session) when is_function(hook, 1), do: hook.(session)

  @doc """
    Blocks until every injected user process has terminated. Users are never
    killed: the test_duration deadline only stops a user from starting a new
    scenario replay, so any replay already in progress runs to completion.
  """
  def await_users(pids) do
    pids
    |> Enum.map(&Process.monitor/1)
    |> Enum.each(fn ref ->
      receive do
        {:DOWN, ^ref, :process, _pid, _reason} -> :ok
      end
    end)

    :ok
  end

  @doc """
    Spawns a virtual user that replays the whole scenario, starting from its own
    copy of [session].

    [replay] selects the replay mode; [iterations] and [test_duration] are
    mutually exclusive, so the caller picks exactly one:
      * {:iterations, n}   - replay the scenario n times, then stop
      * {:until, deadline} - replay the scenario repeatedly until [deadline]
                             (a monotonic time in ms) is reached. Note that
                             the execution may surpass [deadline] until the
                             scenario is executed completely.
  """
  def inject_user(scn_steps, replay \\ {:iterations, 1}, session \\ %{})

  def inject_user(scn_steps, {:iterations, iterations}, session) do
    iterations = if is_integer(iterations) and iterations > 0, do: iterations, else: 1

    Task.start_link(fn ->
      # reduce_while (not reduce) so a :fixed dataset running dry stops this user
      # early instead of replaying with no data.
      Enum.reduce_while(1..iterations, session, fn _iteration, acc ->
        case replay_once(scn_steps, acc) do
          {:ok, session} -> {:cont, session}
          # A step asked to stop this user, or a :fixed dataset ran dry.
          {:terminate_user, session} -> {:halt, session}
          :exhausted -> {:halt, acc}
        end
      end)
    end)
  end

  def inject_user(scn_steps, {:until, deadline}, session) do
    Task.start_link(fn ->
      replay_until(scn_steps, deadline, session)
    end)
  end

  # Replays the scenario back to back until the monotonic [deadline] passes, or a
  # :fixed dataset is exhausted. Always runs at least once, even if the deadline
  # has already elapsed.
  defp replay_until(scn_steps, deadline, session) do
    case replay_once(scn_steps, session) do
      :exhausted ->
        session

      # A step asked to stop this user: retire without starting another replay.
      {:terminate_user, session} ->
        session

      {:ok, session} ->
        if System.monotonic_time(:millisecond) < deadline do
          replay_until(scn_steps, deadline, session)
        else
          session
        end
    end
  end

  # One replay, including its dataset entry. The entry is claimed *before* the
  # replay starts and injected into the session as [:dataset_entry], so steps read
  # it the same way they read any other session data.
  #
  # Returns {:ok, session} or :exhausted when a :fixed dataset has no entry left
  # for this replay — the caller then retires the user without running the
  # scenario, which is what keeps a :fixed run to exactly one pass of the data.
  defp replay_once(scn_steps, session) do
    case Typhoon.Dataset.next() do
      :exhausted ->
        :exhausted

      :no_dataset ->
        run_once(scn_steps, session)

      {:ok, entry} ->
        run_once(scn_steps, Map.put(session, :dataset_entry, entry))
    end
  end

  # Runs every step in the scenario once. The session threads through every step;
  # each step's output is handed to the next step as its previous output. The
  # previous output starts as nil at the beginning of each scenario replay and is
  # not carried across replays (only the session is). Returns the updated session.
  # Returns {:ok, session} normally, or {:terminate_user, session} when a step
  # asked to stop this user — the replay loops use that to retire the user instead
  # of starting another replay.
  defp run_once(scn_steps, session) do
    started_at = System.monotonic_time(:microsecond)

    # Ignoring the session variable here from the output to avoid
    # feeding the output from last step into the first step of a new scenario
    # when iterations of a scenario is more than 1.
    # This ensures each new scenario created will always have the same feed session
    # TODO: revisit this if needed.
    outcome =
      Enum.reduce_while(scn_steps, {session, nil}, fn step = %Typhoon.Step{},
                                                      {session, prev_output} ->
        output = run_step(step, session, prev_output)

        case output do
          :terminate_user -> {:halt, :terminate_user}
          _ -> {:cont, output}
        end
      end)

    duration = System.monotonic_time(:microsecond) - started_at
    Typhoon.Metrics.record_scenario(duration, :completed)

    case outcome do
      :terminate_user -> {:terminate_user, session}
      {_session, _last_output} -> {:ok, session}
    end
  end

  @doc """
    Runs a single step [iterations] times, threading both the session and the
    step's own output into each run (replay). Returns the `{session, output}` from
    the final run so it can be piped into the next step. A nil or non-positive
    iterations count runs the step once.
  """
  def run_step(step = %Typhoon.Step{}, session, prev_output) do
    iterations =
      if is_integer(step.iterations) and step.iterations > 0, do: step.iterations, else: 1

    Enum.reduce_while(1..iterations, {session, prev_output}, fn _iteration,
                                                                {session, prev_output} ->
      task = Task.async(fn -> step.function_ref.(session, prev_output) end)

      case Task.await(task, step.timeout) do
        :terminate_user -> {:halt, :terminate_user}
        {session, out} -> {:cont, {session, out}}
      end
    end)
  end

  # How often the injection scheduler wakes to spawn the users that have come
  # due. A coarse tick lets injection reach arbitrarily high rates: instead of
  # one sleep per user (which can't resolve sub-millisecond gaps), each tick
  # spawns every user whose birth time has passed.
  @tick_ms 10

  @doc """
    Builds the birth-sorted injection specs for a run. Each spec is a map
    `%{birth_ms: offset_from_start, replay: replay_mode}`, where [replay_mode] is
    the `{:iterations, n}` / `{:until, deadline}` term passed to inject_user/3.
    Both injection modes compile down to this same shape:

      * profile set   - a multi-phase load model (ramp up / hold / spike / ramp
                        down). Typhoon.Profile turns the phases into per-user
                        `{birth_ms, death_ms}` offsets; each becomes a spec that
                        replays until an absolute `start + death_ms` deadline, so
                        users self-retire (never killed) as load ramps down.
      * profile nil   - the simpler non-profile model: a fixed [users] count
                        spread evenly across [ramp_up_duration], each replaying by
                        iterations or until the shared test [deadline].

    [start] is the monotonic time (ms) injection began; it anchors the absolute
    profile deadlines.
  """
  def build_injection_specs(config, deadline, start)

  def build_injection_specs(%Typhoon.Config{profile: phases}, _deadline, start)
      when is_list(phases) do
    phases
    |> Typhoon.Profile.compile()
    |> Enum.map(fn %{birth_ms: birth_ms, death_ms: death_ms} ->
      %{birth_ms: birth_ms, replay: {:until, start + death_ms}}
    end)
  end

  def build_injection_specs(config = %Typhoon.Config{}, deadline, _start) do
    # test_duration and iterations are mutually exclusive: when a test_duration is
    # set (deadline != :infinity) users replay until the deadline and iterations is
    # ignored; otherwise users replay iterations times.
    #
    # When :iterations is not defined, A :fixed dataset's size decides how
    # many replays the run performs, so users replay until the data runs out
    # (an :infinity deadline that only Dataset exhaustion ends).
    replay =
      case {deadline, config.dataset} do
        {:infinity, {:fixed, _, _}} ->
          if config.iterations != nil,
            do: {:iterations, config.iterations},
            else: {:until, :infinity}

        {:infinity, {:fixed, _}} ->
          if config.iterations != nil,
            do: {:iterations, config.iterations},
            else: {:until, :infinity}

        {:infinity, _} ->
          {:iterations, config.iterations}

        {_, _} ->
          {:until, deadline}
      end

    users = config.users
    ramp_up_ms = config.ramp_up_duration |> Kernel.to_timeout()

    Kernel.inspect({"Replay:", replay, "users:", users, "ramp_up_ms:", ramp_up_ms})
    |> Logger.info()

    # Spread users evenly across the ramp up window; user i (0-based) is born at
    # i * interval. A zero ramp up births everyone at 0.
    interval_ms = if users > 0, do: div(ramp_up_ms, users), else: 0

    for i <- 0..(users - 1)//1 do
      %{birth_ms: i * interval_ms, replay: replay}
    end
  end

  @doc """
    Runs the birth-sorted [specs] through the batched, absolute-clock scheduler
    and returns the spawned user pids.

    Scheduling is batched and self-correcting:

      * Every [@tick_ms] the scheduler wakes and spawns *all* users whose birth
        time has already passed (not a fixed slice), so a batch that overruns its
        tick is simply caught up by the next wake — drift is absorbed against the
        absolute [start] time rather than accumulated.
      * Each user is spawned via inject_user/3 with its own precomputed replay
        mode.
  """
  def run_injection_ticks([], _scn_steps, _seed_session, _start, pids), do: Enum.reverse(pids)

  def run_injection_ticks(specs, scn_steps, seed_session, start, pids) do
    elapsed = System.monotonic_time(:millisecond) - start

    {due, pending} = Enum.split_while(specs, fn spec -> spec.birth_ms <= elapsed end)

    # Spawn the whole due batch concurrently for faster injection
    # for a large batch as each inject_user is independent.
    # e.g. a spike bringing thousands of users due at once.
    # await_many only waits on the spawns, not on the users' scenario runs.
    new_pids =
      due
      |> Enum.map(fn spec ->
        Task.async(fn -> inject_user(scn_steps, spec.replay, seed_session) end)
      end)
      |> Task.await_many(:infinity)
      |> Enum.flat_map(fn
        {:ok, pid} when is_pid(pid) -> [pid]
        _ -> []
      end)

    pids = Enum.reduce(new_pids, pids, fn pid, acc -> [pid | acc] end)

    case pending do
      [] ->
        Enum.reverse(pids)

      [next | _] ->
        # Sleep until the next tick boundary, but never past the next user's
        # birth, so low injection rates are still injected on time.
        target = min(next_tick(elapsed), next.birth_ms)
        remaining = start + target - System.monotonic_time(:millisecond)
        if remaining > 0, do: Process.sleep(remaining)
        run_injection_ticks(pending, scn_steps, seed_session, start, pids)
    end
  end

  # The next tick boundary strictly after [elapsed] ms, so we always make
  # progress even when elapsed already sits on a boundary.
  defp next_tick(elapsed) do
    (div(elapsed, @tick_ms) + 1) * @tick_ms
  end
end
