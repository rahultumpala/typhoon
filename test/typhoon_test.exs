defmodule TyphoonTest do
  use ExUnit.Case
  import Typhoon.Step

  test "step/3 builds a step struct from a zero-arity function" do
    s = step("connect", fn -> :ok end, 1)
    assert %Typhoon.Step{iterations: 1, needs_prev_output: false} = s
    assert s.function_ref.() == :ok
  end

  test "step/3 rejects a non-zero-arity function" do
    assert_raise RuntimeError, fn -> step("bad", fn _ -> :ok end, 1) end
  end

  test "step/4 chains a one-arity function and threads prev output" do
    [_first, chained] = step(step("a", fn -> 1 end, 1), "b", fn x -> x + 1 end, 1)
    assert %Typhoon.Step{needs_prev_output: true} = chained
    assert chained.function_ref.(1) == 2
  end

  test "run_step replays a step iterations times" do
    {:ok, agent} = Agent.start_link(fn -> 0 end)
    s = step("count", fn -> Agent.update(agent, &(&1 + 1)) end, 5)
    Typhoon.Scenario.run_step(s, nil)
    assert Agent.get(agent, & &1) == 5
  end

  test "run_step threads output across replays of a chained step" do
    [_first, chained] = step(step("seed", fn -> 0 end, 1), "inc", fn x -> x + 1 end, 3)
    assert Typhoon.Scenario.run_step(chained, 0) == 3
  end

  test "inject_user replays the whole scenario iterations times" do
    {:ok, agent} = Agent.start_link(fn -> 0 end)
    scn_steps = [step("count", fn -> Agent.update(agent, &(&1 + 1)) end, 1)]

    {:ok, pid} = Typhoon.Scenario.inject_user(scn_steps, 4)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1000

    assert Agent.get(agent, & &1) == 4
  end

  test "execute_scenario runs before hook, then users, then after hook in order" do
    {:ok, log} = Agent.start_link(fn -> [] end)
    record = fn tag -> Agent.update(log, &[tag | &1]) end

    config = %Typhoon.Config{users: 2, test_duration: nil}
    scn_steps = [step("work", fn -> record.(:user) end, 1)]

    Typhoon.Scenario.execute_scenario(
      scn_steps,
      config,
      fn -> record.(:before) end,
      fn -> record.(:after) end
    )

    events = Agent.get(log, & &1) |> Enum.reverse()
    assert hd(events) == :before
    assert List.last(events) == :after
    assert Enum.count(events, &(&1 == :user)) == 2
  end

  test "execute_scenario treats nil hooks as no-ops" do
    {:ok, agent} = Agent.start_link(fn -> 0 end)
    config = %Typhoon.Config{users: 1, test_duration: nil}
    scn_steps = [step("work", fn -> Agent.update(agent, &(&1 + 1)) end, 1)]

    assert Typhoon.Scenario.execute_scenario(scn_steps, config, nil, nil) == :ok
    assert Agent.get(agent, & &1) == 1
  end

  test "execute_scenario terminates users that outlive test_duration" do
    {:ok, done} = Agent.start_link(fn -> false end)

    config = %Typhoon.Config{users: 1, test_duration: Duration.new!(microsecond: {50_000, 6})}
    # A user that would run for 5s, far beyond the 50ms test_duration.
    scn_steps = [step("slow", fn -> Process.sleep(5000) end, 1)]

    parent = self()

    spawn(fn ->
      Typhoon.Scenario.execute_scenario(scn_steps, config, nil, fn -> Agent.update(done, fn _ -> true end) end)
      send(parent, :scenario_finished)
    end)

    # Should finish well before the user's 5s sleep because the deadline kills it.
    assert_receive :scenario_finished, 2000
    assert Agent.get(done, & &1) == true
  end

  test "await_users returns promptly when the deadline has already passed" do
    slow = spawn(fn -> Process.sleep(5000) end)
    past_deadline = System.monotonic_time(:millisecond) - 1

    parent = self()
    spawn(fn ->
      Typhoon.Scenario.await_users([slow], past_deadline)
      send(parent, :awaited)
    end)

    assert_receive :awaited, 1000
    refute Process.alive?(slow)
  end
end
