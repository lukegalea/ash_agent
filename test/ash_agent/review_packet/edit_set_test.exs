# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.ReviewPacket.EditSetTest do
  use ExUnit.Case, async: true

  alias AshAgent.ReviewPacket.EditSet

  test "within_scope: a path, a directory and a recursive directory" do
    scope = ["lib/a.ex", "docs/", "test/**"]
    assert EditSet.within_scope("lib/a.ex", scope) == :yes
    assert EditSet.within_scope("docs/x/y.md", scope) == :yes
    assert EditSet.within_scope("test/x_test.exs", scope) == :yes
    assert EditSet.within_scope("lib/b.ex", scope) == :no
    assert EditSet.within_scope("docsx", scope) == :no
    assert EditSet.within_scope("lib/a.ex", nil) == :unknown
  end

  test "a rename is inside only if both paths are" do
    assert EditSet.within_scope(["docs/a", "lib/b"], ["docs/"]) == :no
    assert EditSet.within_scope(["docs/a", nil], ["docs/"]) == :yes
  end

  test "coverage and reasons: an empty list is complete, each gap is named" do
    assert EditSet.coverage([]) == :complete
    assert EditSet.coverage([:no_events]) == {:incomplete, [:no_events]}

    reasons =
      EditSet.reasons([], true, [%{resource: "x"}], :not_recorded, %{omitted?: true}, true)

    assert reasons ==
             [
               :no_events,
               :more_events,
               :unknown_resource,
               :file_edits_not_recorded,
               :partly_hidden,
               :records_omitted
             ]

    assert EditSet.reasons(
             [%{}],
             false,
             [%{resource: __MODULE__}],
             :none,
             %{omitted?: false},
             false
           ) ==
             []

    assert EditSet.reasons([%{}], false, [], :unreadable, %{omitted?: false}, false) ==
             [:files_unreadable]
  end

  test "an empty set is incomplete and has no digest" do
    assert EditSet.empty(nil, [:not_run]) == %{
             edits: [],
             records: [],
             files: :none,
             footprint: %{declared: nil, undeclared: []},
             coverage: {:incomplete, [:not_run]},
             digest: nil
           }
  end

  test "touched keeps the last operation of each record and limits what is shown" do
    events = [
      %{resource: "A", record_id: 1, action_type: :create},
      %{resource: "A", record_id: 1, action_type: :destroy},
      %{resource: "B", record_id: 2, action_type: :update}
    ]

    %{shown: shown, omitted?: false} = EditSet.touched(events)
    assert Enum.sort(shown) == [{"A", 1, :destroy}, {"B", 2, :update}]

    many =
      for id <- 1..(EditSet.shown_records() + 1),
          do: %{resource: "A", record_id: id, action_type: :create}

    assert %{omitted?: true, shown: shown} = EditSet.touched(many)
    assert length(shown) == EditSet.shown_records()
  end

  test "a log entry for a name that is not a resource is written under its name" do
    event = %{resource: "Nope.NotAResource", action: :x, action_type: :create}
    assert EditSet.write(event) == %{resource: "Nope.NotAResource", action: :x, type: :create}
    assert EditSet.module("Nope.NotAResource") == nil
  end

  test "with no resolved target every write is undeclared" do
    writes = [%{resource: "X", type: :create, action: :make}]

    assert EditSet.footprint({:error, :gone}, writes, []) ==
             %{declared: nil, undeclared: [%{resource: "X", type: :create, action: :make}]}
  end

  describe "seal/4" do
    @events [%{id: "e1", hash: "h1"}, %{id: "e2", hash: "h2"}]
    @files [%{path: "a", digest: "d"}]

    test "is keyed, and follows the events and the files" do
      key = :crypto.strong_rand_bytes(32)
      assert {:ok, digest} = EditSet.seal({:ok, key}, @events, @files, [])
      assert {:ok, ^digest} = EditSet.seal({:ok, key}, @events, @files, [])
      assert {:ok, other} = EditSet.seal({:ok, key}, @events, [], [])
      assert other != digest
      assert {:ok, under_another_key} = EditSet.seal({:ok, <<1::256>>}, @events, @files, [])
      assert under_another_key != digest

      expected =
        AshAgent.Digest.hmac_hex(key, %{
          "events" => [["e1", "h1"], ["e2", "h2"]],
          "files" => [["a", "d"]]
        })

      assert digest == expected
    end

    test "an incomplete set has no digest, and a missing key binds nothing" do
      assert EditSet.seal({:ok, "k"}, @events, :none, [:more_events]) ==
               {:incomplete, [:more_events]}

      assert EditSet.seal({:error, :gone}, @events, :none, []) == {:incomplete, [:no_key]}
      assert {:ok, _} = EditSet.seal({:ok, "k"}, @events, :none, [])
    end
  end
end
