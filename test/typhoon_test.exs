defmodule TyphoonTest do
  use ExUnit.Case
  import Typhoon.Step

  test "step/3 builds a step struct from a one-arity function" do
    [s] = step("connect", fn session -> {Map.put(session, :connected, true), :ok} end, 1)
    assert %Typhoon.Step{iterations: 1} = s
    assert s.function_ref.(%{}, nil) == {%{connected: true}, :ok}
  end

  test "step/3 accepts a two-arity function that uses the previous output" do
    [s] = step("double", fn session, prev -> {session, prev * 2} end, 1)
    assert s.function_ref.(%{}, 21) == {%{}, 42}
  end

  test "step rejects a function with an unsupported arity" do
    assert_raise RuntimeError, fn -> step("bad", fn -> :ok end, 1) end
    assert_raise RuntimeError, fn -> step("bad", fn _a, _b, _c -> :ok end, 1) end
  end

  test "step/4 chains a step and threads session + previous output" do
    [_first, chained] =
      step(
        step("a", fn s -> {Map.put(s, :x, 1), 10} end, 1),
        "b",
        fn s, prev -> {Map.update!(s, :x, &(&1 + 1)), prev + 5} end,
        1
      )

    assert chained.function_ref.(%{x: 1}, 10) == {%{x: 2}, 15}
  end

  test "a step that does not return a tuple logs and passes session through with nil output" do
    [s] = step("bad_return", fn s -> Map.put(s, :y, 1) end, 1)
    assert s.function_ref.(%{keep: :me}, :prev) == {%{keep: :me}, nil}
  end

  test "a failing step logs and passes the session through with nil output" do
    [s] = step("boom", fn _s -> raise "nope" end, 1)
    assert s.function_ref.(%{keep: :me}, :prev) == {%{keep: :me}, nil}
  end

  test "run_step replays a step iterations times, threading session and own output" do
    # Each replay increments the session counter and doubles its own output.
    [s] =
      step(
        "grow",
        fn session, prev ->
          prev = prev || 1
          {Map.update(session, :count, 1, &(&1 + 1)), prev * 2}
        end,
        3
      )

    assert Typhoon.Scenario.run_step(s, %{}, nil) == {%{count: 3}, 8}
  end

  test "run_once threads the previous output between steps" do
    {:ok, seen} = Agent.start_link(fn -> nil end)

    scn_steps =
      step("produce", fn s -> {s, 21} end, 1)
      |> step(
        "consume",
        fn s, prev ->
          doubled = prev * 2
          {Map.put(s, :result, doubled), doubled}
        end,
        1
      )
      |> step(
        "record",
        fn s, prev -> Agent.update(seen, fn _ -> {s.result, prev} end) && {s, prev} end,
        1
      )

    {:ok, pid} = Typhoon.Scenario.inject_user(scn_steps, {:iterations, 1}, %{})
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1000

    assert Agent.get(seen, & &1) == {42, 42}
  end

  test "previous output resets to nil at the start of each scenario replay" do
    {:ok, seen} = Agent.start_link(fn -> [] end)

    scn_steps = step("first", fn s, prev -> Agent.update(seen, &[prev | &1]) && {s, :out} end, 1)

    {:ok, pid} = Typhoon.Scenario.inject_user(scn_steps, {:iterations, 3}, %{})
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1000

    # First step of every replay sees nil as its previous output.
    assert Agent.get(seen, & &1) == [nil, nil, nil]
  end

  test "inject_user starts each user from the seed session" do
    {:ok, seen} = Agent.start_link(fn -> nil end)
    scn_steps = step("read", fn s -> Agent.update(seen, fn _ -> s.token end) && {s, nil} end, 1)

    {:ok, pid} = Typhoon.Scenario.inject_user(scn_steps, {:iterations, 1}, %{token: "abc"})
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1000

    assert Agent.get(seen, & &1) == "abc"
  end

  test "inject_user replays until the deadline (time-driven)" do
    {:ok, agent} = Agent.start_link(fn -> 0 end)

    scn_steps =
      step("count", fn s -> Agent.update(agent, &(&1 + 1)) && {s, nil} end, 1)
      |> step("tick", fn s -> Process.sleep(10) && {s, nil} end, 1)

    deadline = System.monotonic_time(:millisecond) + 120
    {:ok, pid} = Typhoon.Scenario.inject_user(scn_steps, {:until, deadline}, %{})
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 2000

    assert Agent.get(agent, & &1) > 1
  end

  test "inject_user runs at least once even if the deadline already passed" do
    {:ok, agent} = Agent.start_link(fn -> 0 end)
    scn_steps = step("count", fn s -> Agent.update(agent, &(&1 + 1)) && {s, nil} end, 1)

    past = System.monotonic_time(:millisecond) - 1
    {:ok, pid} = Typhoon.Scenario.inject_user(scn_steps, {:until, past}, %{})
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1000

    assert Agent.get(agent, & &1) == 1
  end

  test "before hook seeds the session, steps see it, after hook receives seed" do
    {:ok, log} = Agent.start_link(fn -> [] end)
    record = fn tag -> Agent.update(log, &[tag | &1]) end

    config = %Typhoon.Config{users: 2, test_duration: nil}
    scn_steps = step("work", fn s -> record.({:user, s.greeting}) && {s, nil} end, 1)

    Typhoon.Scenario.execute_scenario(
      scn_steps,
      config,
      fn session -> record.(:before) && Map.put(session, :greeting, :hello) end,
      fn session -> record.({:after, session.greeting}) && session end
    )

    events = Agent.get(log, & &1) |> Enum.reverse()
    assert hd(events) == :before
    assert List.last(events) == {:after, :hello}
    assert Enum.count(events, &(&1 == {:user, :hello})) == 2
  end

  test "execute_scenario treats nil hooks as no-ops" do
    {:ok, agent} = Agent.start_link(fn -> 0 end)
    config = %Typhoon.Config{users: 1, test_duration: nil}
    scn_steps = step("work", fn s -> Agent.update(agent, &(&1 + 1)) && {s, nil} end, 1)

    # The seed session carries the orchestrating process's pid; execute_scenario
    # runs synchronously in the test process, so that pid is self().
    assert Typhoon.Scenario.execute_scenario(scn_steps, config, nil, nil) == %{user_pid: self()}
    assert Agent.get(agent, & &1) == 1
  end

  test "execute_scenario lets an in-progress replay finish even past test_duration" do
    {:ok, agent} = Agent.start_link(fn -> 0 end)

    # 50ms test_duration, but a single replay takes ~200ms. The replay in progress
    # must run to completion rather than being killed at the deadline.
    config = %Typhoon.Config{users: 1, test_duration: Duration.new!(microsecond: {50_000, 6})}

    scn_steps =
      step("work", fn s -> Process.sleep(200) && {s, nil} end, 1)
      |> step("mark_done", fn s -> Agent.update(agent, &(&1 + 1)) && {s, nil} end, 1)

    assert Typhoon.Scenario.execute_scenario(scn_steps, config, nil, nil) == %{user_pid: self()}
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
    assert Agent.get(agent, & &1) == 1
  end

  describe ":terminate_user" do
    test "a step returning :terminate_user skips the rest of the scenario" do
      {:ok, agent} = Agent.start_link(fn -> [] end)
      config = %Typhoon.Config{users: 1}

      scn_steps =
        step("first", fn s -> Agent.update(agent, &(&1 ++ [:first])) && {s, nil} end, 1)
        |> step("bail", fn _s -> :terminate_user end, 1)
        |> step("never", fn s -> Agent.update(agent, &(&1 ++ [:never])) && {s, nil} end, 1)

      Typhoon.Scenario.execute_scenario(scn_steps, config, nil, nil)

      # "first" ran; the step after the bail did not.
      assert Agent.get(agent, & &1) == [:first]
    end

    test "a step returning :terminate_user stops further replays of that user" do
      {:ok, agent} = Agent.start_link(fn -> 0 end)
      # 5 iterations requested, but the user bails during the first replay.
      config = %Typhoon.Config{users: 1, iterations: 5}

      scn_steps =
        step("count", fn s -> Agent.update(agent, &(&1 + 1)) && {s, nil} end, 1)
        |> step("bail", fn _s -> :terminate_user end, 1)

      Typhoon.Scenario.execute_scenario(scn_steps, config, nil, nil)

      assert Agent.get(agent, & &1) == 1
    end
  end
end
