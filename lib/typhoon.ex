defmodule Typhoon do
  @moduledoc """
  Documentation for `Typhoon.
  """

  defmacro __using__(_env) do
    quote do
      import Typhoon
      import Typhoon.Scenario
      import Typhoon.Config
      import Typhoon.Step
    end
  end

  defmacro typhoon_run(do: block) do
    # Splice the block's AST into the generated function so it is evaluated at
    # runtime in the user module's scope, consistent with typhoon_config/scenario.
    quote do
      def run_load_test() do
        scenarios = unquote(block)
        config = get_typhoon_config()

        scenarios
        |> Enum.each(fn scn ->
          run_scenario(scn, config)
        end)
      end
    end
  end
end
