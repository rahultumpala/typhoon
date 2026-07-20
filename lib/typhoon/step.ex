defmodule Typhoon.Step do
  defstruct [
    :function_ref,
    :timeout,
    :iterations,
    needs_prev_output: false
  ]

  require Logger

  @doc """
    [function_ref]
      must be a zero arity function if it is the first step
      else it must be a 1 arity function
  """
  def step(description, function_ref, iterations) do
    arity = Function.info(function_ref) |> Keyword.get(:arity)

    if arity != 0 do
      raise "Arity of the first function in a series of steps must be 0."
    end

    wrapped_function_ref = fn ->
      try do
        output = function_ref.()
        output
      rescue
        error ->
          Kernel.inspect({"Error while running the step '#{description}'. ", error})
          |> Logger.error()
      end
    end

    %__MODULE__{
      function_ref: wrapped_function_ref,
      timeout: :infinity,
      iterations: iterations
    }
  end

  def step(prev_step, description, function_ref, iterations) do
    arity = Function.info(function_ref) |> Keyword.get(:arity)

    if arity != 1 do
      raise "Arity of a chained function in a series of steps must be 1."
    end

    wrapped_function_ref = fn prev_output ->
      try do
        output = function_ref.(prev_output)
        output
      rescue
        error ->
          Kernel.inspect({"Error while running the step '#{description}'. ", error})
          |> Logger.error()
      end
    end

    [prev_step] ++
      [
        %__MODULE__{
          function_ref: wrapped_function_ref,
          timeout: :infinity,
          iterations: iterations,
          needs_prev_output: true
        }
      ]
  end

  @doc """
    Helper to add delay between steps.
  """
  def delay(duration = %Duration{}) do
    wrapped_function_ref = fn ->
      Kernel.to_timeout(duration) |> Process.sleep()
    end

    %__MODULE__{
      function_ref: wrapped_function_ref,
      timeout: :infinity,
      iterations: 1,
      needs_prev_output: false
    }
  end

  def delay(prev_step, duration = %Duration{}) do
    wrapped_function_ref = fn _ ->
      Kernel.to_timeout(duration) |> Process.sleep()
    end

    [prev_step] ++
      [
        %__MODULE__{
          function_ref: wrapped_function_ref,
          timeout: :infinity,
          iterations: 1,
          needs_prev_output: true
        }
      ]
  end
end
