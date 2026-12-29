# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Changes.Accept do
  @moduledoc """
  The `accept` action's work: a person accepts what a completed run did, bound to the digest
  of what they read (`AshAgent.Run`, "Accepting a run that completed").

  Accepting is a person-only act (`AshAgent.Mission.Person`): an automation principal, or an
  acceptance asked for from inside an agent's work, is refused. It records `accepted_digest`,
  `accepted_by` (the principal) and `accepted_at`, and writes nothing else of the run.

  What it is refused for is said from the run as it was read: it has not completed, or it is
  accepted already. The action's filter holds the same conditions against the run as it is when
  it is written, so of two acceptances at once the second matches no row and is refused as a
  stale record.
  """

  use Ash.Resource.Change

  alias AshAgent.Mission.Person
  alias AshAgent.Run.Info

  @impl true
  def change(changeset, _opts, context) do
    identity = Info.execution_identity(changeset.resource)

    changeset
    |> Ash.Changeset.before_action(fn changeset ->
      Person.require(changeset, identity, context, "accept a run", fn changeset, principal ->
        Ash.Changeset.force_change_attributes(changeset, %{
          accepted_digest: Ash.Changeset.get_argument(changeset, :digest),
          accepted_by: AshAgent.Digest.canonical(principal),
          accepted_at: DateTime.utc_now()
        })
      end)
    end)
    |> refuse(changeset.data)
  end

  defp refuse(changeset, %{status: status}) when status != :completed do
    Ash.Changeset.add_error(changeset,
      field: :status,
      message: "only a completed run is accepted; this one is #{status}"
    )
  end

  defp refuse(changeset, %{accepted_at: %DateTime{}}) do
    Ash.Changeset.add_error(changeset,
      field: :accepted_at,
      message: "the run is accepted already; an acceptance is recorded once"
    )
  end

  defp refuse(changeset, _run), do: changeset
end
