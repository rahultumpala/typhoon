defmodule Typhoon.Step do
  alias Typhoon.Helper

  defstruct [
    :function_ref,
    :timeout,
    :iterations,
    :user_function_ref_name,
    # The step's description, used as the metric label. nil for internal steps
    # (e.g. delays), which are not measured.
    :name
  ]

  defimpl String.Chars, for: __MODULE__ do
    alias Typhoon.Helper

    def to_string(step = %Typhoon.Step{}) do
      """
        Typhoon.Step{
          name: #{step.name},
          function_ref: #{step.user_function_ref_name}
          timeout: #{step.timeout},
          iterations: #{step.iterations}
        }
      """
    end
  end

  require Logger

  @doc """
    Builds the first step in a scenario.

    [function_ref] is either:
      * 1-arity `fn session -> {updated_session, output} end` - ignores the
        previous step's output, or
      * 2-arity `fn session, prev_output -> {updated_session, output} end` -
        receives the previous step's output.

    Every step must return a `{updated_session, current_step_output}` tuple. The
    session threads through the whole scenario; the output is handed to the next
    step's second argument.
  """
  def step(description, function_ref, iterations) do
    [build_step(description, function_ref, iterations)]
  end

  @doc """
    Chains a step onto a previous step (or list of steps). Same [function_ref]
    contract as `step/3`.
  """
  def step(prev_step, description, function_ref, iterations) do
    prev_step ++ [build_step(description, function_ref, iterations)]
  end

  # Wraps the user function so both the session and the previous output flow
  # through implicitly: the runner always calls the wrapper as
  # `fn session, prev_output -> {session, output} end`, adapting to the user
  # function's arity. A step that raises, or returns anything other than a
  # {session, output} tuple, logs the error and terminates its user.
  defp build_step(description, function_ref, iterations) do
    arity = Function.info(function_ref) |> Keyword.get(:arity)

    unless arity in [1, 2] do
      raise "A step function must take 1 argument (session) or 2 arguments (session, prev_output)."
    end

    # name of the function provided by the user when defining the step.
    # Used for printing.
    user_function_ref_name = Helper.convert_function_to_name(function_ref)

    # The wrapper is the metric seam: it is called exactly once per execution and
    # already knows the outcome (ok vs error) from its try/rescue and tuple check.
    # It times the actual user function and records {duration, outcome} for this
    # step, then returns the {session, output} 2-tuple unchanged so the threading
    # contract (and existing callers) are untouched.
    wrapped_function_ref = fn session, prev_output ->
      started_at = System.monotonic_time(:microsecond)

      {result, outcome} =
        try do
          value =
            if arity == 1, do: function_ref.(session), else: function_ref.(session, prev_output)

          case value do
            {updated_session, output} ->
              {{updated_session, output}, :ok}

            :terminate_user ->
              {:terminate_user, :error}

            other ->
              Kernel.inspect(
                {"Terminating User. Step '#{description}' must return a {session, output} tuple, got: ",
                 other}
              )
              |> Logger.error()

              {:terminate_user, :error}
          end
        rescue
          error ->
            Kernel.inspect(
              {"Terminating User. Error while running the step '#{description}'. ", error,
               __STACKTRACE__}
            )
            |> Logger.error()

            {:terminate_user, :error}
        end

      duration = System.monotonic_time(:microsecond) - started_at
      Typhoon.Metrics.record_step(description, duration, outcome)

      result
    end

    %__MODULE__{
      function_ref: wrapped_function_ref,
      timeout: :infinity,
      iterations: iterations,
      name: description,
      user_function_ref_name: user_function_ref_name
    }
  end

  @doc """
    Helper to add delay between steps. Transparent to threading: both the session
    and the previous step's output pass through unchanged.
  """
  def delay(duration = %Duration{}) do
    [build_delay(duration)]
  end

  def delay(prev_step, duration = %Duration{}) do
    prev_step ++ [build_delay(duration)]
  end

  defp build_delay(duration) do
    wrapped_function_ref = fn session, prev_output ->
      Kernel.to_timeout(duration) |> Process.sleep()
      {session, prev_output}
    end

    %__MODULE__{
      function_ref: wrapped_function_ref,
      timeout: :infinity,
      iterations: 1,
      name: "#{duration} delay injected by Typhoon"
    }
  end

  def build_final_storage_step(table_name) do
    Logger.info(
      "Creating a named table with name :#{table_name} for storing final step results against the key :final_results."
    )

    table = :ets.new(table_name, [:duplicate_bag, :public, :named_table])

    store_fn = fn session, prev_output ->
      :ets.insert(table, {:final_results, prev_output})
      {session, prev_output}
    end

    %__MODULE__{
      function_ref: store_fn,
      timeout: :infinity,
      iterations: 1,
      name: "Final step result storage"
    }
  end

  @doc """
    Helper fn to consume additional values from Dataset.
    Raises if no dataset was defined, or if the consumer
    ran out of entries (in fixed datasets).
    [map_identifier] is the key against which the
    consumed entries are stored, in the session map.
  """
  def dataset_consume(count, map_identifier) do
    [build_dataset_consume(count, map_identifier)]
  end

  @doc """
    Chains a dataset_consume step onto a previous step (or list of steps).
  """
  def dataset_consume(prev_step, count, map_identifier) do
    prev_step ++ [build_dataset_consume(count, map_identifier)]
  end

  # Returns the step struct itself. dataset_consume/2 wraps it in a list so it can
  # start a chain the same way step/3 does; dataset_consume/3 appends it to one.
  defp build_dataset_consume(count, map_identifier) do
    name = "Dataset_consume - #{map_identifier} x #{count}"

    wrapped_fn_ref = fn session, prev_output ->
      started_at = System.monotonic_time(:microsecond)

      {items, outcome} =
        Enum.reduce_while(1..count, {[], :ok}, fn _, {acc, _outcome} ->
          case Typhoon.Dataset.next() do
            :exhausted -> {:halt, {[], :error}}
            :no_dataset -> {:halt, {[], :error}}
            {:ok, entry} -> {:cont, {acc ++ [entry], :ok}}
          end
        end)

      duration = System.monotonic_time(:microsecond) - started_at

      Typhoon.Metrics.record_step(
        name,
        duration,
        outcome
      )

      {Map.put(session, map_identifier, items), prev_output}
    end

    %__MODULE__{
      function_ref: wrapped_fn_ref,
      timeout: :infinity,
      iterations: 1,
      name: name
    }
  end
end
