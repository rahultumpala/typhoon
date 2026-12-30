defmodule Mix.Tasks.Typhoon.Run do
  @moduledoc """
  Runs a Typhoon load test defined in a script file.

      mix typhoon.run path/to/load_test.exs

  The file must define a module that `use`s `Typhoon` and calls `typhoon_run`,
  which generates a `run_load_test/0` function. The task compiles the file,
  finds the module(s) that define `run_load_test/0`, and invokes each one.

  Example script (`load_test.exs`):

  ```
      defmodule LoadTest do
        use Typhoon

        typhoon_config do
          [users: 10, iterations: 5]
        end

        scenario "Ping" do
          step("ping", fn session -> {session, :ok} end, 1)
        end

        typhoon_run do
          ["Ping"]
        end
      end
  ```
  """

  use Mix.Task

  @shortdoc "Runs a Typhoon load test from a script file"

  # Use app.config, not app.start: this compiles the project and loads all code
  # paths (so Typhoon's macros/modules and the project's deps are available) but
  # does NOT boot the application's supervision tree. This is important when load-test
  # files live inside the repo of the service being tested — Typhoon must not
  # start the very service it is load-testing from the outside.
  @requirements ["app.config"]

  @impl Mix.Task
  def run(args) do
    case args do
      [path | other_args] ->
        config_overrides = validate_config_overrides(other_args)
        run_file(path, config_overrides)

      [] ->
        Mix.raise("Usage: mix typhoon.run PATH\n\nExpected a path to a load test script file.")
    end
  end

  defp run_file(path, config_overrides = %Typhoon.Config{}) do
    unless File.regular?(path) do
      Mix.raise("Load test file not found: #{path}")
    end

    modules =
      path
      |> Code.compile_file()
      |> Enum.map(fn {module, _binary} -> module end)

    case Enum.filter(modules, &exports_run_load_test?/1) do
      [] ->
        Mix.raise(
          "No load test found in #{path}. " <>
            "The file must define a module that uses Typhoon and calls `typhoon_run`."
        )

      load_tests ->
        Enum.each(load_tests, fn module ->
          Mix.shell().info("----- Running load test Module: #{inspect(module)}")
          module.run_load_test(config_overrides)
        end)
    end
  end

  defp exports_run_load_test?(module) do
    function_exported?(module, :run_load_test, 1)
  end

  defp validate_config_overrides(args) do
    dry_run_mode = Enum.member?(args, "--dry-run")
    args = args |> Enum.filter(&(&1 != "--dry-run"))

    args_processed =
      args
      |> Enum.chunk_every(2)
      |> Enum.into(%{}, fn [arg_name, arg_val] ->
        cond do
          String.starts_with?(arg_name, "--") == false || invalid_argument?(arg_name) ->
            Mix.raise("Unrecognized CLI argument #{arg_name}")

          true ->
            arg_name = arg_name |> String.replace("--", "")
            {arg_name, arg_val}
        end
      end)

    config_overrides = args_processed |> create_typhoon_config()
    config_overrides = %Typhoon.Config{config_overrides | dry_run: dry_run_mode}
    config_overrides
  end

  defp create_typhoon_config(args = %{}) do
    %Typhoon.Config{
      users: Map.get(args, "users") |> parse_integer("users"),
      test_duration: Map.get(args, "duration", "") |> parse_duration_config(),
      iterations: Map.get(args, "iterations") |> parse_integer("iterations")
    }
  end

  defp parse_duration_config(duration_str) do
    cond do
      duration_str == "" ->
        nil

      Regex.match?(~r/^[0-9]+[s|m]$/, duration_str) == false ->
        Mix.raise(
          "Unrecognized value for specifying duration \"#{duration_str}\". Supported suffixes are 's' for seconds and 'm' for minutes."
        )

      String.ends_with?(duration_str, "m") ->
        {duration, _} = duration_str |> String.split("m") |> Enum.at(0) |> Integer.parse()
        Duration.new!(minute: duration)

      String.ends_with?(duration_str, "s") ->
        {duration, _} = duration_str |> String.split("s") |> Enum.at(0) |> Integer.parse()
        Duration.new!(second: duration)

      true ->
        nil
    end
  end

  defp parse_integer(nil, _arg_name), do: nil

  defp parse_integer(arg_val, arg_name) do
    if :error == Integer.parse(arg_val),
      do: Mix.raise("Unexpected value '#{arg_val}' found for '#{arg_name}'. Expected an integer.")

    {int, rest} = Integer.parse(arg_val)

    case rest do
      "" ->
        int

      _ ->
        Mix.raise("Unexpected value '#{arg_val}' found for '#{arg_name}'. Expected an integer.")
    end

    int
  end

  defp invalid_argument?(name) do
    cond do
      name in ["--users", "--duration", "--iterations"] ->
        false

      true ->
        true
    end
  end
end
