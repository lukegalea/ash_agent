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
  and becomes `:approved`.
  """

  use Ash.Resource.Change

  alias AshAgent.Mission.{Approval, Info, NotAPerson}

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.before_action(changeset, &approve(&1, context))
  end

  defp approve(changeset, context) do
    identity = Info.execution_identity(changeset.resource)
    shown = Ash.Changeset.get_argument(changeset, :digest)
    current = Approval.digest(changeset.data)

    case principal(identity, changeset, context) do
      {:ok, %{type: :person} = principal} ->
        if shown == current do
          Ash.Changeset.force_change_attributes(changeset, %{
            status: :approved,
            approved_by: AshAgent.Digest.canonical(principal),
            approved_at: DateTime.utc_now(),
            approval_digest: current
          })
        else
          Ash.Changeset.add_error(changeset,
            field: :digest,
            message: "the mission changed since it was shown; approve what it holds now"
          )
        end

      {:ok, principal} ->
        Ash.Changeset.add_error(changeset, NotAPerson.exception(principal: principal))

      {:error, reason} ->
        Ash.Changeset.add_error(
          changeset,
          AshAgent.Invocation.NoPrincipal.exception(reason: reason)
        )
    end
  end

  # An approval asked for from inside an agent's work (an in-loop tool call carries
  # `ash_agent.run_id`, an executing invocation `ash_agent.invocation_id`) is the agent's,
  # whoever it runs as: refused as not a person.
  defp principal(identity, changeset, context) do
    case changeset.context do
      %{ash_agent: %{run_id: _}} -> {:ok, %{type: :automation, id: "agent run"}}
      %{ash_agent: %{invocation_id: _}} -> {:ok, %{type: :automation, id: "invocation"}}
      _direct -> identity.principal_for(context.actor, Map.from_struct(context))
    end
  end
end
