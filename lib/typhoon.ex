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
      defp get_config(scn, config_overrides = %Typhoon.Config{}) do
        try do
          get_typhoon_config(scn, config_overrides)
        rescue
          FunctionClauseError -> get_typhoon_config(:global, config_overrides)
          UndefinedFunctionError -> get_typhoon_config(:global, config_overrides)
        end
      end

      def run_load_test(config_overrides = %Typhoon.Config{}) do
        scenarios = unquote(block)

        scenarios
        |> Enum.each(fn scn ->
          case scn do
            desc when is_binary(desc) ->
              config = get_config(desc, config_overrides)
              run_scenario(desc, config)

            {module, desc} ->
              config = get_config(desc, config_overrides)
              Kernel.apply(module, :run_scenario, [desc, config])
          end
        end)
      end
    end
  end

  defmacro import_scenarios(module, path) do
    quote do
      Code.require_file(unquote(path), __DIR__) |> IO.inspect()
      Code.ensure_loaded!(unquote(module))
    end
  end
end
