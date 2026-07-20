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
end
