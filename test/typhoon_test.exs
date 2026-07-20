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

    {:ok, pid} = Typhoon.Scenario.inject_user(scn_steps, {:iterations, 4})
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1000

    assert Agent.get(agent, & &1) == 4
  end

  test "inject_user replays the whole scenario until the deadline (time-driven)" do
    {:ok, agent} = Agent.start_link(fn -> 0 end)
    # Each replay takes ~10ms; a 120ms window should fit several replays.
    scn_steps = [step("tick", fn -> Process.sleep(10) end, 1)]
    scn_steps = [step("count", fn -> Agent.update(agent, &(&1 + 1)) end, 1) | scn_steps]

    deadline = System.monotonic_time(:millisecond) + 120
    {:ok, pid} = Typhoon.Scenario.inject_user(scn_steps, {:until, deadline})
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2000

    # Time-driven: iterations count is irrelevant, ran more than once.
    assert Agent.get(agent, & &1) > 1
  end

  test "inject_user runs at least once even if the deadline already passed" do
    {:ok, agent} = Agent.start_link(fn -> 0 end)
    scn_steps = [step("count", fn -> Agent.update(agent, &(&1 + 1)) end, 1)]

    past = System.monotonic_time(:millisecond) - 1
    {:ok, pid} = Typhoon.Scenario.inject_user(scn_steps, {:until, past})
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1000

    assert Agent.get(agent, & &1) == 1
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

  test "execute_scenario lets an in-progress replay finish even past test_duration" do
    {:ok, agent} = Agent.start_link(fn -> 0 end)

    # 50ms test_duration, but a single replay takes ~200ms. The replay in progress
    # must run to completion rather than being killed at the deadline.
    config = %Typhoon.Config{users: 1, test_duration: Duration.new!(microsecond: {50_000, 6})}

    scn_steps = [
      step("work", fn -> Process.sleep(200) end, 1),
      %Typhoon.Step{
        function_ref: fn -> Agent.update(agent, &(&1 + 1)) end,
        timeout: :infinity,
        iterations: 1
      }
    ]

    assert Typhoon.Scenario.execute_scenario(scn_steps, config, nil, nil) == :ok
    # The step after the long sleep still ran, proving the replay wasn't killed.
    assert Agent.get(agent, & &1) == 1
  end

  test "await_users blocks until every user finishes naturally" do
    {:ok, agent} = Agent.start_link(fn -> 0 end)

    {:ok, pid} =
      Task.start_link(fn ->
        Process.sleep(50)
        Agent.update(agent, &(&1 + 1))
      end)

    assert Typhoon.Scenario.await_users([pid]) == :ok
    # await_users only returns after the task's work completed.
    assert Agent.get(agent, & &1) == 1
  end
end
