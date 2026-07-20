defmodule Typhoon.Config do
  defstruct [
    :users,
    :test_duration,
    ramp_up_duration: Duration.new!(second: 0),
    ramp_down_duration: Duration.new!(second: 0),
    iterations: 1,
    parallel: false
  ]

  defmacro typhoon_config(do: block) do
    {config, []} = Code.eval_quoted(block)
    config = build_from_list(config)

    quote do
      def get_typhoon_config(), do: unquote(config)
    end
  end

  def build_from_list(params) when is_list(params) do
    Kernel.struct!(__MODULE__, params)
  end
end
