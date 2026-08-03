defmodule Typhoon.Dataset do
  @moduledoc """
  Feeds data to virtual users, one entry per scenario replay.

  A dataset is configured as a tuple in `typhoon_config`:

      dataset: {:fixed, "users.csv", :csv}
      dataset: {:circular, "payloads.json", :json_array}
      dataset: {:circular, "raw.txt"}                    # format defaults to :lines
      dataset: {:fixed, "custom.txt", &decode_line/1}    # custom parser

  ## Modes

    * `:fixed` — every entry is used exactly once. The dataset size, not
      `iterations`, determines how many replays the run performs; a user that
      finds the dataset exhausted retires after its current replay.
    * `:circular` — entries cycle for as long as the test runs, so a dataset
      smaller than the replay count simply repeats.

  ## Formats

    * `:lines` — one entry per line, trimmed (the default)
    * `:csv` — one entry per line, split on commas into a list of trimmed fields.
      No header handling: if the file has a header row, drop it in a custom parser.
    * `:json_array` — the file holds a JSON array; each element is one entry
    * a 1-arity function — receives the file path and must return a List of entries.

  ## Storage

  Entries are parsed once, before injection, into a tuple held in
  `:persistent_term` — `:erlang.element/2` is then constant-time and copies
  nothing into the calling process, so a user reading an entry pays no cost
  proportional to dataset size.

  The read cursor cannot live in `:persistent_term` (each write there triggers a
  global scan), so it is an `:atomics` counter instead. `:atomics.add_get/3` is
  lock-free and hands every caller a distinct value, which is what makes
  `:fixed` mode's exactly-once guarantee hold across concurrent users without a
  coordinating process.
  """
  require Logger

  @key :typhoon_dataset

  @doc """
  Parses the dataset and stores it for the run. A nil dataset is a no-op, so runs
  without one skip this entirely.
  """
  def load(nil), do: :ok

  def load({mode, path}), do: load({mode, path, :lines})

  def load({mode, path, format}) when mode in [:fixed, :circular] do
    unload()

    Kernel.inspect({"Loading Dataset with mode:", mode, "Path: ", path, "Format: ", format})
    |> Logger.info()

    parsed = parse(path, format)

    unless is_list(parsed) do
      raise ArgumentError,
            "dataset parser for #{inspect(path)} must return a list of entries, got: " <>
              inspect(parsed)
    end

    entries = List.to_tuple(parsed)

    :persistent_term.put(@key, %{
      mode: mode,
      entries: entries,
      size: tuple_size(entries),
      # 1 unsigned counter, starting at 0; the first add_get returns 1.
      cursor: :atomics.new(1, signed: false)
    })

    :ok
  end

  @doc "Drops the dataset if one is loaded."
  def unload do
    :persistent_term.erase(@key)
    :ok
  end

  @doc """
  Claims the next entry for one scenario replay.

  Returns `{:ok, entry}`, `:exhausted` when a `:fixed` dataset is used up, or
  `:no_dataset` when the run has none configured. Each caller gets a distinct
  index, so entries are never handed out twice in `:fixed` mode.
  """
  def next do
    case :persistent_term.get(@key, nil) do
      nil ->
        :no_dataset

      %{size: 0} ->
        :exhausted

      %{mode: mode, entries: entries, size: size, cursor: cursor} ->
        # Atomic, so no two users can receive the same n.
        n = :atomics.add_get(cursor, 1, 1)

        case mode do
          :fixed when n > size -> :exhausted
          :fixed -> {:ok, :erlang.element(n, entries)}
          # Wrap back to the start; n is 1-based, element/2 is too.
          :circular -> {:ok, :erlang.element(rem(n - 1, size) + 1, entries)}
        end
    end
  end

  @doc "Number of entries loaded, or 0 when no dataset is active."
  def size do
    case :persistent_term.get(@key, nil) do
      nil -> 0
      %{size: size} -> size
    end
  end

  defp parse(path, :json_array) do
    path |> File.read!() |> JSON.decode!()
  end

  defp parse(path, :csv) do
    parse_lines(path, fn line -> line |> String.split(",") |> Enum.map(&String.trim/1) end)
  end

  defp parse(path, :lines), do: parse_lines(path, & &1)

  # A custom parser owns the whole file: it receives only the path and is
  # responsible for reading and splitting it into entries.
  defp parse(path, fun) when is_function(fun, 1), do: fun.(path)

  # Streams the file so a large dataset is never held twice: as a list of lines
  # and again as the parsed tuple.
  defp parse_lines(path, fun) do
    path
    |> File.stream!()
    |> Stream.map(&String.trim_trailing(&1, "\n"))
    |> Stream.reject(&(&1 == ""))
    |> Stream.map(fun)
    |> Enum.to_list()
  end
end
