# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Approval.BasisTest do
  @moduledoc false
  use AshAgent.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  require Ash.Expr
  require Ash.Query

  alias AshAgent.Approval.{Basis, Posture}
  alias AshAgent.Invocation.Approval
  alias AshAgent.Test.{Authority, CredentialCheck, Domain, Invocation}

  defmodule HostDomain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      resource AshAgent.Approval.BasisTest.Accepting
    end
  end

  defmodule Loaded do
    @moduledoc "A module calculation, so what uses it is worked out in Elixir, on loaded values."
    use Ash.Resource.Calculation

    @impl true
    def load(_query, _opts, _context), do: [:approval_basis]

    @impl true
    def calculate(rows, _opts, _context), do: Enum.map(rows, & &1.approval_basis)
  end

  defmodule Accepting do
    @moduledoc "A host's resource over the same rows, with an action that accepts the basis."
    use Ash.Resource,
      domain: AshAgent.Approval.BasisTest.HostDomain,
      data_layer: AshPostgres.DataLayer

    postgres do
      table "invocations"
      repo AshAgent.Test.Repo
      migrate? false
    end

    attributes do
      uuid_primary_key :id
      attribute :invocation_key, :string, public?: true
      attribute :target, :string, public?: true
      attribute :approval_basis, AshAgent.Approval.Basis, public?: true
    end

    calculations do
      calculate :loaded, AshAgent.Approval.Basis, AshAgent.Approval.BasisTest.Loaded
      calculate :shown, AshAgent.Approval.Basis, expr(loaded)
    end

    actions do
      defaults [:read]
      create :add, accept: [:invocation_key, :target, :approval_basis]
      update :record, accept: [:approval_basis], primary?: true
    end
  end

  @suspend "AshAgent.Test.CredentialCheck.suspend"

  # Joined from its parts, so this file is not what makes the atom exist.
  defp retired, do: Enum.join(["sole", "administrator"], "_")
  defp legacy, do: hd(Basis.legacy())

  # Words the type does not list: one no atom exists for, one whose atom surely does.
  # The last two are listed words in another case or with a space.
  defp strangers,
    do: ["basis_#{Ash.UUID.generate()}", "standard", "false", "", "Four_Eyes", "small_team "]

  setup do
    on_exit(&Authority.restore/0)

    Authority.set_posture(:small_team)
    nurse = %{id: Ash.UUID.generate()}
    Authority.set_holders(:credentialing_committee, [nurse.id])
    %{nurse: nurse}
  end

  # An approved row that has not run.
  defp approved!(nurse) do
    check =
      CredentialCheck
      |> Ash.Changeset.for_create(:record, %{licence_number: "RN-#{System.unique_integer()}"})
      |> Ash.create!()

    row =
      Domain.invoke!(@suspend, %{"id" => check.id}, %{key: "basis:#{Ash.UUID.generate()}"},
        actor: nurse
      )

    Domain.apply_decision!(row, %{outcome: :approved, decided_by_id: nurse.id})
  end

  defp store!(row, word) do
    query = from(i in "invocations", where: i.id == type(^row.id, Ecto.UUID))
    assert {1, _} = AshAgent.Test.Repo.update_all(query, set: [approval_basis: word])
    row
  end

  defp accepting(row), do: Ash.get!(Accepting, row.id)

  # A write whose value only the database knows.
  defp write_expression(row, word) do
    row
    |> Ash.Changeset.for_update(:record, %{})
    |> Ash.Changeset.atomic_update(:approval_basis, Ash.Expr.expr(fragment("?::text", ^word)))
    |> Ash.update()
  end

  defp create_expression(value) do
    Accepting
    |> Ash.Changeset.for_create(:add, %{
      invocation_key: "basis:#{Ash.UUID.generate()}",
      target: @suspend
    })
    |> Ash.Changeset.atomic_set(:approval_basis, value)
    |> Ash.create()
  end

  defp stored(row) do
    AshAgent.Test.Repo.one!(
      from(i in "invocations", where: i.id == type(^row.id, Ecto.UUID), select: i.approval_basis)
    )
  end

  describe "the type" do
    test "the legacy value is the retired word, with a label of its own" do
      assert Enum.map(Basis.legacy(), &to_string/1) == [retired()]
      refute legacy() in Posture.bases()
      assert Basis.label(legacy()) =~ "retired"

      labels = Enum.map(Basis.values(), &Basis.label/1)
      assert labels == Enum.uniq(labels)
    end

    test "only a value of the past is past" do
      assert Enum.filter(Basis.values(), &Basis.past?/1) == [legacy(), :unknown]
      refute Basis.past?(nil)
    end

    test "a stored word loads as what is listed, and any other as unknown" do
      for basis <- Basis.written() ++ Basis.legacy() do
        assert Ash.Type.cast_stored(Basis, to_string(basis), []) == {:ok, basis}
      end

      for word <- strangers() do
        assert Ash.Type.cast_stored(Basis, word, []) == {:ok, :unknown}
      end

      assert Ash.Type.cast_stored(Basis, nil, []) == {:ok, nil}
    end

    test "a value already loaded is loaded as itself, and an atom outside the list as unknown" do
      for basis <- Basis.values() do
        assert Ash.Type.cast_stored(Basis, basis, []) == {:ok, basis}
      end

      assert Ash.Type.cast_stored(Basis, :standard, []) == {:ok, :unknown}
    end

    test "only what an approval decided today may record is accepted" do
      for basis <- Basis.written(), value <- [basis, to_string(basis)] do
        assert Ash.Type.cast_input(Basis, value, []) == {:ok, basis}
      end

      for value <- [retired(), legacy(), String.upcase(retired()), :unknown, "unknown", 1, %{}] do
        assert {:error, _refused} = Ash.Type.cast_input(Basis, value, [])
      end
    end

    test "the generator gives every value written today, and none of the past" do
      generated = Basis |> Ash.Type.generator([]) |> Enum.take(500) |> Enum.uniq()
      assert Enum.sort(generated) == Enum.sort(Basis.written())
    end
  end

  describe "a row that stores a value of the past" do
    test "is read, in a list with others, and its word is left as it is", %{nurse: nurse} do
      today = approved!(nurse)
      old = nurse |> approved!() |> store!(retired())
      strange = nurse |> approved!() |> store!(hd(strangers()))
      word = stored(strange)

      ids = [today.id, old.id, strange.id]

      assert Invocation
             |> Ash.Query.filter(id in ^ids)
             |> Ash.read!()
             |> Map.new(&{&1.id, &1.approval_basis}) ==
               %{today.id => :small_team, old.id => legacy(), strange.id => :unknown}

      assert {stored(old), stored(strange)} == {retired(), word}
    end

    test "is shown as it is by a calculation worked out in Elixir", %{nurse: nurse} do
      for {word, basis} <- [
            {"four_eyes", :four_eyes},
            {retired(), legacy()},
            {hd(strangers()), :unknown}
          ] do
        row = nurse |> approved!() |> store!(word) |> accepting()
        assert Ash.load!(row, :shown).shown == basis
      end
    end

    test "can be looked for by the retired word, not by unknown", %{nurse: nurse} do
      approved!(nurse)
      old = nurse |> approved!() |> store!(retired())

      for value <- [retired(), String.upcase(retired()), legacy()] do
        assert [%{id: id}] =
                 Invocation |> Ash.Query.filter_input(%{approval_basis: value}) |> Ash.read!()

        assert id == old.id
      end

      assert {:error, %Ash.Error.Invalid{}} =
               Invocation |> Ash.Query.filter_input(%{approval_basis: "unknown"}) |> Ash.read()
    end

    test "does not run: its claim is stale, whoever approved it", %{nurse: nurse} do
      for word <- [retired() | strangers()] do
        row = nurse |> approved!() |> store!(word)

        assert Approval.stale_reason(Domain.get_invocation!(row.id)) == "approval_basis_retired"
        assert :stale = Domain.execute_invocation!(%{"id" => row.id}, actor: %{id: "machinery"})

        stale = Domain.get_invocation!(row.id)
        assert {stale.status, stale.error_code} == {:stale, "approval_basis_retired"}
        assert stored(row) == word
      end
    end

    test "once stale is asked again with a new key: the same key returns the old row", %{
      nurse: nurse
    } do
      row = nurse |> approved!() |> store!(retired())
      assert :stale = Domain.execute_invocation!(%{"id" => row.id}, actor: %{id: "machinery"})

      again = &Domain.invoke!(@suspend, row.args, %{key: &1}, actor: nurse)

      assert %{id: id, status: :stale} = again.(row.invocation_key)
      assert id == row.id
      assert %{status: :awaiting_approval} = again.("basis:#{Ash.UUID.generate()}")
    end
  end

  describe "a write of a value of the past" do
    test "is refused as a change, forced or not", %{nurse: nurse} do
      row = approved!(nurse)

      for value <- [legacy(), retired(), :unknown],
          change <- [
            &Ash.Changeset.change_attribute/3,
            &Ash.Changeset.force_change_attribute/3
          ] do
        changeset = row |> Ash.Changeset.new() |> change.(:approval_basis, value)
        assert [%{field: :approval_basis}] = changeset.errors
      end
    end

    test "is refused by an action that accepts the basis", %{nurse: nurse} do
      row = accepting(approved!(nurse))

      for value <- [legacy(), retired(), :unknown] do
        assert {:error, %Ash.Error.Invalid{}} =
                 row
                 |> Ash.Changeset.for_update(:record, %{approval_basis: value})
                 |> Ash.update()

        assert %{status: :error} =
                 Accepting
                 |> Ash.Query.filter(id == ^row.id)
                 |> Ash.bulk_update(:record, %{approval_basis: value}, return_errors?: true)
      end

      assert stored(row) == "small_team"
    end

    test "is refused inside an expression", %{nurse: nurse} do
      row = approved!(nurse)

      for word <- [retired(), "unknown"] do
        assert {:error, error} = write_expression(accepting(row), word)
        assert Exception.message(error) =~ "must be one of"
      end

      assert stored(row) == "small_team"
      assert {:ok, _row} = write_expression(accepting(row), "four_eyes")
      assert stored(row) == "four_eyes"
    end

    test "is refused inside an expression on a create" do
      for word <- [retired(), "unknown" | strangers()] -- ["Four_Eyes"] do
        assert {:error, error} = create_expression(Ash.Expr.expr(fragment("?::text", ^word)))
        assert Exception.message(error) =~ "must be one of"
      end

      for word <- Enum.map(Basis.written(), &Atom.to_string/1) do
        assert {:ok, row} = create_expression(Ash.Expr.expr(fragment("?::text", ^word)))
        assert stored(row) == word
        assert Atom.to_string(row.approval_basis) == word
      end

      assert {:ok, row} = create_expression(Ash.Expr.expr(fragment("NULL::text")))
      assert stored(row) == nil
    end

    # The write the type's docs name: Ash does not ask the type about it.
    test "is not refused in a wrapped expression on a create" do
      wrapped = {:atomic, Ash.Expr.expr(fragment("?::text", ^retired()))}

      assert {:ok, row} = create_expression(wrapped)
      assert stored(row) == retired()
      assert Basis.past?(Domain.get_invocation!(row.id).approval_basis)
    end

    test "is not refused in a wrapped expression on an update, and still decides nothing", %{
      nurse: nurse
    } do
      row = approved!(nurse)
      wrapped = {:atomic, Ash.Expr.expr(fragment("?::text", ^retired()))}

      assert %{status: :success} =
               Accepting
               |> Ash.Query.filter(id == ^row.id)
               |> Ash.bulk_update(:record, %{}, atomic_update: %{approval_basis: wrapped})

      assert stored(row) == retired()
      assert Approval.stale_reason(Domain.get_invocation!(row.id)) == "approval_basis_retired"
    end

    test "a basis a decision computes is always one that may be written" do
      assert Posture.bases() == Basis.written()
    end
  end
end
