defmodule Typhoon.DatasetTest do
  # Not async: the dataset lives in a single :persistent_term key per run.
  use ExUnit.Case

  alias Typhoon.Dataset

  setup do
    on_exit(&Dataset.unload/0)
    :ok
  end

  defp write!(name, contents) do
    path = Path.join(System.tmp_dir!(), name)
    File.write!(path, contents)
    on_exit(fn -> File.rm(path) end)
    path
  end

  describe "formats" do
    test ":lines is the default and trims blank lines" do
      path = write!("ds_lines.txt", "a\nb\n\nc\n")

      Dataset.load({:circular, path})

      assert Dataset.size() == 3
      assert Dataset.next() == {:ok, "a"}
      assert Dataset.next() == {:ok, "b"}
      assert Dataset.next() == {:ok, "c"}
    end

    test ":csv splits each line into trimmed fields" do
      path = write!("ds.csv", "alice, 30\nbob, 25\n")

      Dataset.load({:fixed, path, :csv})

      assert Dataset.next() == {:ok, ["alice", "30"]}
      assert Dataset.next() == {:ok, ["bob", "25"]}
    end

    test ":json_array yields one entry per array element" do
      path = write!("ds.json", ~s([{"id": 1}, {"id": 2}]))

      Dataset.load({:fixed, path, :json_array})

      assert Dataset.size() == 2
      assert Dataset.next() == {:ok, %{"id" => 1}}
      assert Dataset.next() == {:ok, %{"id" => 2}}
    end

    test "a custom parser receives the file path and returns the entry list" do
      path = write!("ds_custom.txt", "1;2;3")

      # The parser owns the whole file: it reads and splits it however it likes,
      # which is what makes non-line-oriented formats possible.
      parser = fn p ->
        p |> File.read!() |> String.split(";") |> Enum.map(&String.to_integer/1)
      end

      Dataset.load({:fixed, path, parser})

      assert Dataset.size() == 3
      assert Dataset.next() == {:ok, 1}
      assert Dataset.next() == {:ok, 2}
      assert Dataset.next() == {:ok, 3}
    end

    test "a parser that returns a non-list raises at load time" do
      path = write!("ds_bad_parser.txt", "a\nb\n")

      assert_raise ArgumentError, ~r/must return a list of entries/, fn ->
        Dataset.load({:fixed, path, fn _p -> %{not: :a_list} end})
      end
    end

    test "a JSON file holding an object rather than an array raises" do
      path = write!("ds_obj.json", ~s({"id": 1}))

      assert_raise ArgumentError, ~r/must return a list of entries/, fn ->
        Dataset.load({:fixed, path, :json_array})
      end
    end
  end

  describe "modes" do
    test ":fixed hands out every entry exactly once, then reports :exhausted" do
      path = write!("ds_fixed.txt", "a\nb\n")

      Dataset.load({:fixed, path})

      assert Dataset.next() == {:ok, "a"}
      assert Dataset.next() == {:ok, "b"}
      assert Dataset.next() == :exhausted
      # Still exhausted on further calls.
      assert Dataset.next() == :exhausted
    end

    test ":circular wraps back to the first entry" do
      path = write!("ds_circ.txt", "a\nb\n")

      Dataset.load({:circular, path})

      assert Dataset.next() == {:ok, "a"}
      assert Dataset.next() == {:ok, "b"}
      assert Dataset.next() == {:ok, "a"}
      assert Dataset.next() == {:ok, "b"}
    end

    test ":fixed never hands the same entry to two concurrent readers" do
      entries = Enum.map_join(1..500, "\n", &Integer.to_string/1)
      path = write!("ds_concurrent.txt", entries)

      Dataset.load({:fixed, path})

      # 20 processes drain the dataset concurrently; the union of what they claim
      # must be all 500 entries with no duplicates.
      claimed =
        1..20
        |> Task.async_stream(fn _ -> drain([]) end, max_concurrency: 20)
        |> Enum.flat_map(fn {:ok, list} -> list end)

      assert length(claimed) == 500
      assert Enum.sort(claimed) == Enum.map(1..500, &Integer.to_string/1) |> Enum.sort()
    end
  end

  defp drain(acc) do
    case Dataset.next() do
      {:ok, entry} -> drain([entry | acc])
      :exhausted -> acc
    end
  end

  describe "no dataset" do
    test "load(nil) is a no-op and next/0 reports :no_dataset" do
      assert Dataset.load(nil) == :ok
      assert Dataset.next() == :no_dataset
      assert Dataset.size() == 0
    end

    test "an empty file is immediately exhausted" do
      path = write!("ds_empty.txt", "")

      Dataset.load({:fixed, path})

      assert Dataset.size() == 0
      assert Dataset.next() == :exhausted
    end
  end

  describe "dataset_consume/2" do
    test "claims [count] extra entries into the session under [map_identifier]" do
      path = write!("ds_consume.txt", "a\nb\nc\nd\n")
      Dataset.load({:fixed, path})

      [step] = Typhoon.Step.dataset_consume(3, :batch)
      {session, _out} = step.function_ref.(%{}, nil)

      assert session.batch == ["a", "b", "c"]
      # Entries are claimed, so the next read continues where it left off.
      assert Dataset.next() == {:ok, "d"}
    end

    test "reports an error and yields no entries when the data runs out" do
      path = write!("ds_consume_short.txt", "a\n")
      Dataset.load({:fixed, path})

      [step] = Typhoon.Step.dataset_consume(3, :batch)
      {session, _out} = step.function_ref.(%{}, nil)

      assert session.batch == []
    end

    test "reports an error when no dataset is configured" do
      Dataset.unload()

      [step] = Typhoon.Step.dataset_consume(2, :batch)
      {session, _out} = step.function_ref.(%{}, nil)

      assert session.batch == []
    end

    test "the 3-arity form appends to a previous step's list" do
      path = write!("ds_consume_chain.txt", "a\nb\n")
      Dataset.load({:circular, path})

      steps =
        Typhoon.Step.step("first", fn s -> {s, nil} end, 1)
        |> Typhoon.Step.dataset_consume(2, :batch)
        |> List.flatten()

      assert length(steps) == 2
      assert List.last(steps).name == "dataset_consume - batch x 2"
    end

    test "the 2-arity form can start a chain, like step/3" do
      steps =
        Typhoon.Step.dataset_consume(2, :batch)
        |> Typhoon.Step.step("then", fn s -> {s, nil} end, 1)
        |> List.flatten()

      assert Enum.map(steps, & &1.name) == ["dataset_consume - batch x 2", "then"]
    end
  end

  describe "integration with a scenario run" do
    test "a :fixed dataset runs exactly once through the data, regardless of users" do
      path = write!("ds_run.txt", Enum.map_join(1..25, "\n", &Integer.to_string/1))
      {:ok, agent} = Agent.start_link(fn -> [] end)

      config = %Typhoon.Config{users: 4, dataset: {:fixed, path}}

      scn_steps =
        Typhoon.Step.step(
          "consume",
          fn session ->
            Agent.update(agent, &[session.dataset_entry | &1])
            {session, nil}
          end,
          1
        )
        |> List.flatten()

      Typhoon.Scenario.execute_scenario(scn_steps, config, nil, nil)

      seen = Agent.get(agent, & &1)
      # 25 entries, each consumed exactly once by one of the 4 users.
      assert length(seen) == 25
      assert Enum.sort(seen) == Enum.sort(Enum.map(1..25, &Integer.to_string/1))
    end

    test "a :circular dataset keeps feeding users for the whole run" do
      path = write!("ds_run_circ.txt", "a\nb\n")
      {:ok, agent} = Agent.start_link(fn -> [] end)

      # 3 iterations each for 2 users = 6 replays from a 2-entry dataset.
      config = %Typhoon.Config{users: 2, iterations: 3, dataset: {:circular, path}}

      scn_steps =
        Typhoon.Step.step(
          "consume",
          fn session ->
            Agent.update(agent, &[session.dataset_entry | &1])
            {session, nil}
          end,
          1
        )
        |> List.flatten()

      Typhoon.Scenario.execute_scenario(scn_steps, config, nil, nil)

      seen = Agent.get(agent, & &1)
      assert length(seen) == 6
      # Every entry came from the dataset, and both entries were used.
      assert Enum.all?(seen, &(&1 in ["a", "b"]))
      assert Enum.uniq(Enum.sort(seen)) == ["a", "b"]
    end

    test "an explicit iterations caps a :fixed dataset instead of draining it" do
      path = write!("ds_run_capped.txt", Enum.map_join(1..25, "\n", &Integer.to_string/1))
      {:ok, agent} = Agent.start_link(fn -> [] end)

      # iterations is set, so it wins: 2 users x 3 replays = 6, not all 25 entries.
      config = %Typhoon.Config{users: 2, iterations: 3, dataset: {:fixed, path}}

      scn_steps =
        Typhoon.Step.step(
          "consume",
          fn session ->
            Agent.update(agent, &[session.dataset_entry | &1])
            {session, nil}
          end,
          1
        )
        |> List.flatten()

      Typhoon.Scenario.execute_scenario(scn_steps, config, nil, nil)

      assert length(Agent.get(agent, & &1)) == 6
    end
  end
end
