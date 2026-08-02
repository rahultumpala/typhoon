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
      [path | _] ->
        run_file(path)

      [] ->
        Mix.raise("Usage: mix typhoon.run PATH\n\nExpected a path to a load test script file.")
    end
  end

  defp run_file(path) do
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
          Mix.shell().info("Running load test Module: #{inspect(module)}")
          module.run_load_test()
        end)
    end
  end

  defp exports_run_load_test?(module) do
    function_exported?(module, :run_load_test, 0)
  end
end
