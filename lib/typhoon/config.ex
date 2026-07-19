defmodule Typhoon.Config do
  defstruct [
    :users,
    :ramp_up_duration,
    :test_duration,
    :ramp_down_duration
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
