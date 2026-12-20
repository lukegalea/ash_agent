# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Changes.Approve do
  @moduledoc """
  The `approve` action's work: a person approves a mission, binding what they saw.

    * **Only a person acting as themselves approves.** The host's
      `c:AshAgent.ExecutionIdentity.principal_for/2` must name the actor a `:person`
      principal; an automation principal, even one acting for a person, is refused, and so
      is an approval asked for from inside an agent's work (a tool call of a run or an
      executing invocation), whoever that work runs as. Who of the people may approve
      which mission is the host's policy.
    * **The approval binds the digest the person was shown** (`digest`, from
      `AshAgent.Mission.Approval.digest/1`). It must be the digest of what the mission
      holds when the approval is written: a mission revised after the person looked is
      refused, and they look again.

  The mission records `approved_by` (the principal), `approved_at` and `approval_digest`,
  and becomes `:approved`. It also records the host's pins (`AshAgent.Mission.Pins`), and
  the digest a person is shown is the one over the mission with those pins:
  `AshAgent.Mission.Approval.digest/2`.
  """

  use Ash.Resource.Change

  alias AshAgent.Mission.{Approval, Info, Person, Pins}

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.before_action(changeset, &approve(&1, context))
  end

  defp approve(changeset, context) do
    identity = Info.execution_identity(changeset.resource)

    Person.require(changeset, identity, context, "approve a mission", fn changeset, principal ->
      shown = Ash.Changeset.get_argument(changeset, :digest)
      pins = Pins.current(changeset.data)
      current = changeset.data |> struct!(pins) |> Approval.digest()

      if shown == current do
        Ash.Changeset.force_change_attributes(changeset, %{
          status: :approved,
          approved_by: AshAgent.Digest.canonical(principal),
          approved_at: DateTime.utc_now(),
          approval_digest: current
        })
        |> Ash.Changeset.force_change_attributes(pins)
      else
        Ash.Changeset.add_error(changeset,
          field: :digest,
          message: "the mission changed since it was shown; approve what it holds now"
        )
      end
    end)
  end
end
