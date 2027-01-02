# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Sealed.SealArguments do
  @moduledoc """
  A host's own sealing, for one with a key per subject: each cloaked field that arrives as an
  argument is sealed into `encrypted_<field>` and the argument removed, while the changes run.
  It looks at nothing later, and seals nothing it does not find there.
  """

  use Ash.Resource.Change

  alias AshAgent.Test.Sealed.Vault

  @impl true
  def change(changeset, opts, _context) do
    if Vault.style() == :change,
      do: Enum.reduce(opts[:fields], changeset, &seal/2),
      else: changeset
  end

  defp seal(field, changeset) do
    case Ash.Changeset.fetch_argument(changeset, field) do
      {:ok, value} ->
        sealed = value && value |> :erlang.term_to_binary() |> Vault.seal() |> Base.encode64()

        changeset
        |> Ash.Changeset.force_change_attribute(
          String.to_existing_atom("encrypted_#{field}"),
          sealed
        )
        |> Ash.Changeset.delete_argument(field)

      :error ->
        changeset
    end
  end
end
