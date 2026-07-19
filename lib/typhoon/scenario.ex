defmodule Typhoon.Scenario do
  defstruct [:steps, :config, :before_scenario, :after_scenario]

  defmacro scenario(description, do: block) do
    {scn_steps, []} = Code.eval_quoted(block)

    quote do
      def run_scenario(unquote(description), config = %Typhoon.Config{}) do
        steps = unquote(scn_steps)
        IO.inspect({"Running the task '#{description}' with steps:", steps})
      end
    end
  end
end
