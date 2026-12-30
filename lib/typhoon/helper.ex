defmodule Typhoon.Helper do
  def convert_function_to_name(fun) when is_function(fun) do
    mod = Function.info(fun, :module) |> elem(1)
    name = Function.info(fun, :name) |> elem(1)
    arity = Function.info(fun, :arity) |> elem(1)
    "#{mod}.#{name}/#{arity}"
  end
end
