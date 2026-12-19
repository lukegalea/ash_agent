# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.EffectsFootprintTest do
  @moduledoc false
  use ExUnit.Case, async: false

  import Spark.Test

  alias AshAgent.Effects.{Effect, Footprint, Info}
  alias AshAgent.Effects.Footprint.Violation
  alias AshAgent.Test.Footprint.{Audit, Domain, Line, Order}
  alias Spark.Error.DslError

  @domains [Domain]

  defp order, do: Ash.create!(Order, %{name: "o"})

  describe "declaring edits" do
    test "an action's declared edits are read back" do
      assert Info.effect(Order, :ship).edits == [{Audit, [:create]}]
      assert Info.effect(Order, :ship_quietly).edits == []
    end

    test "to_map/1 names edits only when declared, sorted, so other digests hold" do
      assert Effect.to_map(Info.effect(Order, :ship))["edits"] == [
               %{"resource" => inspect(Audit), "types" => ["create"]}
             ]

      refute Map.has_key?(Effect.to_map(Info.effect(Order, :ship_quietly)), "edits")

      shuffled = %{
        Info.effect(Order, :ship)
        | edits: [{Order, [:update, :create, :update]}, {Audit, [:destroy, :create]}]
      }

      assert Effect.to_map(shuffled)["edits"] == [
               %{"resource" => inspect(Audit), "types" => ["create", "destroy"]},
               %{"resource" => inspect(Order), "types" => ["create", "update"]}
             ]
    end

    test "an edit that is not a resource, names an action type it lacks, or repeats fails compilation" do
      error =
        assert_dsl_error %DslError{} do
          defmodule Elixir.AshAgent.EffectsFootprintTest.NotAResource do
            use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

            effects do
              action :go, kind: :edit, edits: [{String, [:update]}]
            end

            actions do
              update :go
            end

            attributes do
              uuid_primary_key :id
            end
          end
        end

      assert error.message =~ "String, which is not an Ash resource"

      error =
        assert_dsl_error %DslError{} do
          defmodule Elixir.AshAgent.EffectsFootprintTest.NoSuchType do
            use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

            effects do
              action :go, kind: :edit, edits: [{AshAgent.Test.Footprint.Audit, [:destroy]}]
            end

            actions do
              update :go
            end

            attributes do
              uuid_primary_key :id
            end
          end
        end

      assert error.message =~ "has no :destroy action"

      error =
        assert_dsl_error %DslError{} do
          defmodule Elixir.AshAgent.EffectsFootprintTest.Twice do
            use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

            effects do
              action :go,
                kind: :edit,
                edits: [
                  {AshAgent.Test.Footprint.Audit, [:create]},
                  {AshAgent.Test.Footprint.Audit, [:create]}
                ]
            end

            actions do
              update :go
            end

            attributes do
              uuid_primary_key :id
            end
          end
        end

      assert error.message =~ "more than once"
    end
  end

  describe "derive/2" do
    test "is the action's own resource and type, and the declared edits" do
      assert Footprint.derive(Order, :ship) == %{Order => [:update], Audit => [:create]}
      assert Footprint.derive(Order, :ship_quietly) == %{Order => [:update]}
    end

    test "includes what manage_relationship changes can write" do
      assert Footprint.derive(Order, :place) == %{Order => [:create], Line => [:create]}
    end

    test "a read action writes nothing" do
      assert Footprint.derive(Order, :read) == %{}
    end
  end

  describe "observing writes" do
    test "observe/2 lists the writes made through actions, in order" do
      order = order()

      {_result, writes} =
        Footprint.observe(@domains, fn -> Ash.update!(order, %{}, action: :ship) end)

      assert Enum.map(writes, &{&1.resource, &1.type}) == [{Order, :update}, {Audit, :create}]
      assert Enum.all?(writes, &(&1.action in [:ship, :create]))
    end

    test "reads and writes outside the function are not listed" do
      order = order()
      {_result, writes} = Footprint.observe(@domains, fn -> Ash.read!(Order) end)
      assert writes == []
      Ash.update!(order, %{}, action: :ship)
      {_result, again} = Footprint.observe(@domains, fn -> :ok end)
      assert again == []
    end

    test "a bulk write is listed with its resource" do
      order = order()

      {_result, writes} =
        Footprint.observe(@domains, fn ->
          Ash.bulk_update!([order], :ship, %{}, return_errors?: true, strategy: :stream)
        end)

      assert {Order, :update} in Enum.map(writes, &{&1.resource, &1.type})
    end

    test "a destroy that runs as a bulk update is still listed as a destroy" do
      ref = make_ref()
      config = %{owner: self(), ref: ref, resources: %{}}

      Footprint.handle_event(
        [:ash, :ash_agent_test_footprint, :bulk_update, :start],
        %{},
        %{resource: Line, action: :destroy},
        config
      )

      assert_received {^ref, %{resource: Line, action: :destroy, type: :destroy}}
    end

    test "a function that raises still detaches, and its error is raised on" do
      before = footprint_handler_ids()

      assert_raise RuntimeError, "boom", fn ->
        Footprint.observe(@domains, fn -> raise "boom" end)
      end

      assert footprint_handler_ids() -- before == []
    end
  end

  defp footprint_handler_ids do
    for %{id: {Footprint, _} = id} <- :telemetry.list_handlers([:ash]), do: id
  end

  describe "checking a footprint" do
    test "a declared write passes and the result is returned" do
      order = order()

      assert %Order{} =
               Footprint.assert_within!(Order, :ship, @domains, fn ->
                 Ash.update!(order, %{}, action: :ship)
               end)
    end

    test "an undeclared write fails, naming the resource and type" do
      order = order()

      error =
        assert_raise Violation, fn ->
          Footprint.assert_within!(Order, :ship_quietly, @domains, fn ->
            Ash.update!(order, %{}, action: :ship_quietly)
          end)
        end

      assert error.writes |> Enum.map(&{&1.resource, &1.type}) == [{Audit, :create}]
      assert Exception.message(error) =~ "create AshAgent.Test.Footprint.Audit"
    end

    test "the host's machinery is left out" do
      order = order()

      assert {_result, []} =
               Footprint.check(
                 Order,
                 :ship_quietly,
                 @domains,
                 fn -> Ash.update!(order, %{}, action: :ship_quietly) end,
                 machinery: [Audit]
               )
    end

    test "a preview with an empty footprint finds any write" do
      order = order()

      {_result, writes} =
        Footprint.observe(@domains, fn -> Ash.update!(order, %{}, action: :ship) end)

      assert Footprint.undeclared(%{}, writes) |> length() == 2
    end
  end

  describe "watching a target" do
    setup do
      id = {__MODULE__, make_ref()}
      parent = self()

      :telemetry.attach(
        id,
        [:ash_agent, :footprint, :undeclared],
        fn _event, measurements, metadata, _config ->
          send(parent, {:undeclared, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)
    end

    test "an undeclared write emits telemetry with no values, and goes ahead" do
      order = order()
      before = length(Ash.read!(Audit))

      result =
        Footprint.watch(Order, :ship_quietly, [], fn ->
          Ash.update!(order, %{}, action: :ship_quietly)
        end)

      assert %Order{} = result
      assert length(Ash.read!(Audit)) == before + 1

      assert_received {:undeclared, %{count: 1},
                       %{
                         target: "AshAgent.Test.Footprint.Order.ship_quietly",
                         resource: Audit,
                         action_type: :create
                       } = metadata}

      assert Map.keys(metadata) |> Enum.sort() == [:action_type, :resource, :target]
    end

    test "a declared write and a machinery write emit nothing" do
      order = order()
      Footprint.watch(Order, :ship, [], fn -> Ash.update!(order, %{}, action: :ship) end)

      Footprint.watch(Order, :ship_quietly, [Audit], fn ->
        Ash.update!(order, %{}, action: :ship_quietly)
      end)

      refute_received {:undeclared, _, _}
    end
  end
end
