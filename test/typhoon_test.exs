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
end
