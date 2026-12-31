defmodule Typhoon.Config do
  defstruct [
    :users,
    :test_duration,
    # A load profile: an ordered list of phases describing how concurrency
    # changes over time (see Typhoon.Profile). When set, it supersedes
    # users/ramp_up_duration/test_duration and drives the whole run.
    :profile,
    :dataset,
    # Accepts a 2 element tuple {true, ets_table_name} to write the results of final step
    # so they can be accessed in after_scenario hook.
    :final_step_aggregation,
    ramp_up_duration: Duration.new!(second: 0),
    ramp_down_duration: Duration.new!(second: 0),
    # Defaults to nil (not 1) so "iterations was never set" is distinguishable
    # from "iterations was set to 1": a :fixed dataset only lets its size decide
    # the replay count when iterations is undefined. An unset iterations still
    # runs a user once (see inject_user/3).
    iterations: nil,
    parallel: false,
    dry_run: false
  ]

  defimpl String.Chars, for: __MODULE__ do
    def to_string(config = %Typhoon.Config{}) do
      Map.from_struct(config)
      |> Enum.reduce("", fn {key, val}, acc ->
        acc <> " #{key}: #{val}\n"
      end)
    end
  end

  defimpl String.Chars, for: Duration do
    def to_string(dur = %Duration{}) do
      Duration.to_string(dur)
    end
  end

  defmacro typhoon_config(do: block) do
    # Splice the block's AST into the generated function so the config list is
    # evaluated at runtime in the user module's scope. Evaluating here at compile
    # time would both lose access to that scope and produce a %Config{} struct
    # (with %Duration{} terms) that is not valid quoted AST to unquote back in.
    quote do
      def get_typhoon_config(overrides = %{}) do
        unquote(block) |> Typhoon.Config.build_from_list(overrides)
      end

      def get_typhoon_config(:global, overrides = %{} \\ %{}) do
        unquote(block) |> Typhoon.Config.build_from_list(overrides)
      end
    end
  end

  # same as typhoon_config but allows overriding config per scenario.
  defmacro typhoon_config(scenario_desc, do: block) when is_binary(scenario_desc) do
    quote do
      def get_typhoon_config(unquote(scenario_desc), overrides = %{}) do
        unquote(block) |> Typhoon.Config.build_from_list(overrides)
      end
    end
  end

  def build_from_list(params, overrides = %{} \\ %{})
      when is_list(params) do
    __MODULE__
    |> struct!(params)
    |> struct!(overrides)
  end
end
