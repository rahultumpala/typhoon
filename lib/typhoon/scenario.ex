defmodule Typhoon.Scenario do
  defstruct [:steps, :config, :before_scenario, :after_scenario]

  import Typhoon.Step

  defmacro scenario(description, opts) do
    {block, opts} = Keyword.pop!(opts, :do)
    before_hook = Keyword.get(opts, :before_scenario)
    after_hook = Keyword.get(opts, :after_scenario)
    {scn_steps, []} = Code.eval_quoted(block)

    quote do
      def run_scenario(unquote(description), config = %Typhoon.Config{}) do
        scn_steps = unquote(scn_steps) |> List.flatten()
        IO.inspect({"Running the task '#{unquote(description)}' with steps:", scn_steps})
        execute_scenario(scn_steps, config, unquote(before_hook), unquote(after_hook))
      end
    end
  end

  @doc """
    Runs a scenario end to end for the given config:
      1. invokes [before_hook] (a zero arity fn or nil) before any users are injected,
      2. injects users (with ramp up) and waits for every user to finish,
      3. invokes [after_hook] (a zero arity fn or nil) once the run is complete.
  """
  def execute_scenario(scn_steps, config = %Typhoon.Config{}, before_hook, after_hook) do
    run_hook(before_hook)

    # The test may run for at most [test_duration], measured from when injection
    # begins. A nil test_duration means no limit (wait for users indefinitely).
    deadline = test_deadline(config.test_duration)

    user_pids =
      generate_steps(config, scn_steps)
      # Should not run these simulation steps in parallel
      |> Enum.map(fn step = %Typhoon.Step{} ->
        # Simulation steps don't require any args as of now.
        step.function_ref.()
      end)
      |> Enum.flat_map(fn
        {:ok, pid} when is_pid(pid) -> [pid]
        _ -> []
      end)

    await_users(user_pids, deadline)

    run_hook(after_hook)
  end

  # Returns a monotonic time (ms) by which the test must end, or :infinity when
  # no test_duration is configured.
  defp test_deadline(nil), do: :infinity

  defp test_deadline(duration = %Duration{}) do
    System.monotonic_time(:millisecond) + Kernel.to_timeout(duration)
  end

  @doc """
    Invokes a scenario hook. Accepts a zero arity function or nil (no-op).
  """
  def run_hook(nil), do: :ok

  def run_hook(hook) when is_function(hook, 0), do: hook.()

  @doc """
    Blocks until every injected user process has terminated, or until [deadline]
    (a monotonic time in ms, or :infinity) is reached. Any user still running when
    the deadline passes is terminated so the test does not exceed its duration.
  """
  def await_users(pids, deadline \\ :infinity) do
    monitors = Enum.map(pids, fn pid -> {pid, Process.monitor(pid)} end)

    still_running =
      Enum.reduce(monitors, monitors, fn {_pid, ref}, remaining ->
        case receive_down(ref, deadline) do
          :down -> List.keydelete(remaining, ref, 1)
          :timeout -> remaining
        end
      end)

    # Deadline hit: stop any users that are still running. Users are spawned with
    # Task.start_link, so unlink before killing to avoid the exit signal
    # propagating back and taking down the process running the test.
    Enum.each(still_running, fn {pid, ref} ->
      Process.demonitor(ref, [:flush])
      Process.unlink(pid)
      Process.exit(pid, :kill)
    end)

    :ok
  end

  # Waits for the :DOWN of [ref], bounded by [deadline] (monotonic ms or :infinity).
  defp receive_down(ref, deadline) do
    timeout =
      case deadline do
        :infinity -> :infinity
        _ -> max(deadline - System.monotonic_time(:millisecond), 0)
      end

    receive do
      {:DOWN, ^ref, :process, _pid, _reason} -> :down
    after
      timeout -> :timeout
    end
  end

  def inject_user(scn_steps, iterations \\ 1) do
    iterations = if is_integer(iterations) and iterations > 0, do: iterations, else: 1

    Task.start_link(fn ->
      # Replay the whole scenario [iterations] times for this virtual user.
      Enum.each(1..iterations, fn _iteration ->
        scn_steps
        |> Enum.reduce(nil, fn step = %Typhoon.Step{}, acc ->
          run_step(step, acc)
        end)
      end)
    end)
  end

  @doc """
    Runs a single step [iterations] times, threading each run's output into the
    next run (replay). Returns the output of the final run so it can be piped
    into the next step. A nil or non-positive iterations count runs the step once.
  """
  def run_step(step = %Typhoon.Step{}, prev_output) do
    iterations = if is_integer(step.iterations) and step.iterations > 0, do: step.iterations, else: 1

    Enum.reduce(1..iterations, prev_output, fn _iteration, acc ->
      task =
        Task.async(fn ->
          if step.needs_prev_output do
            step.function_ref.(acc)
          else
            step.function_ref.()
          end
        end)

      Task.await(task, step.timeout)
    end)
  end

  @doc """
    Generates a list of interleaved [inject_user] and [delay] steps
    to simulate ramp up and to create processes for each user.
  """
  def generate_steps(config = %Typhoon.Config{}, scn_steps) do
    # wrapped function to provide a zero arity inject_user fn to the auto generated steps definition
    # traps the current scenario steps as closure
    wrapepd_inject_fn = fn ->
      inject_user(scn_steps, config.iterations)
    end

    # first Ramp up
    ramp_up_duration_microseconds = config.ramp_up_duration |> to_timeout() |> Kernel.*(1000)
    users = config.users
    interval_ms = div(ramp_up_duration_microseconds, users)

    steps = generate_user_injection_steps_with_delay(users, wrapepd_inject_fn, interval_ms)

    steps
  end

  @doc """
    Generates steps with inject_user and delay to simulate ramp up conditions.
    If ramp up duration is 0 then returns a list of inject_user steps.
  """
  def generate_user_injection_steps_with_delay(users_count, inject_fn, interval_ms, steps \\ []) do
    cond do
      users_count > 0 ->
        steps =
          cond do
            interval_ms > 0 ->
              [
                step("autogenerated: inject user", inject_fn, 1),
                delay(Duration.new!(microsecond: {interval_ms, 6}))
                | generate_user_injection_steps_with_delay(
                    users_count - 1,
                    inject_fn,
                    interval_ms
                  )
              ]

            interval_ms == 0 ->
              [
                step("autogenerated: inject user", inject_fn, 1)
                | generate_user_injection_steps_with_delay(
                    users_count - 1,
                    inject_fn,
                    interval_ms
                  )
              ]
          end

        steps

      users_count == 0 ->
        steps
    end
  end
end
