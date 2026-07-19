defmodule TyphoonTest do
  use ExUnit.Case
  doctest Typhoon

  test "greets the world" do
    assert Typhoon.hello() == :world
  end
end
