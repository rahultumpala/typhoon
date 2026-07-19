defmodule Typhoon.Scenario do
  defstruct [:steps, :config, :before_scenario, :after_scenario]

  defmacro scenario(description(do: block)) do
    # Do something
  end
end
