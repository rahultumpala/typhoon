defmodule Typhoon.Helper do
  def convert_function_to_name(fun) when is_function(fun) do
    mod = Function.info(fun, :module) |> elem(1)
    name = Function.info(fun, :name) |> elem(1)
    arity = Function.info(fun, :arity) |> elem(1)
    "#{mod}.#{name}/#{arity}"
  end

  def parse_duration_config(duration_str) do
    cond do
      duration_str == nil || duration_str == "" ->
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

  def parse_integer(nil, _arg_name), do: nil

  def parse_integer(arg_val, arg_name) do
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
end
