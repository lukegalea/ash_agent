# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Person do
  @moduledoc """
  The person-only acts on agent work: approving a mission, deciding a run that waits on
  review, accepting one that completed, extending a mission run's envelope, and pausing or
  resuming any run.

  Only a person acting as themselves may do them. The host's
  `c:AshAgent.ExecutionIdentity.principal_for/2` must name the actor a `:person` principal;
  an automation principal, even one acting for a person, is refused, and so is an act asked
  for from inside an agent's work (a tool call of a run carries `ash_agent.run_id`, an
  executing invocation `ash_agent.invocation_id`), whoever that work runs as.
  """

  alias AshAgent.Mission.NotAPerson

  @doc """
  Runs `then` with the person principal when the actor is one, else adds the refusal to
  `changeset`. `act` names the act in the refusal ("approve a mission").
  """
  @spec require(Ash.Changeset.t(), module(), map(), String.t(), (Ash.Changeset.t(), map() ->
                                                                   Ash.Changeset.t())) ::
          Ash.Changeset.t()
  def require(changeset, identity, context, act, then) do
    case principal(identity, changeset, context) do
      {:ok, %{type: :person} = principal} ->
        then.(changeset, principal)

      {:ok, principal} ->
        Ash.Changeset.add_error(changeset, NotAPerson.exception(principal: principal, act: act))

      {:error, reason} ->
        Ash.Changeset.add_error(
          changeset,
          AshAgent.Invocation.NoPrincipal.exception(reason: reason)
        )
    end
  end

  @doc false
  # Who the actor is. Says nothing of whether they may act: `require/5` does.
  @spec principal(module(), Ash.Changeset.t(), map()) :: {:ok, map()} | {:error, term()}
  def principal(identity, changeset, context) do
    case changeset.context do
      %{ash_agent: %{run_id: _}} -> {:ok, %{type: :automation, id: "agent run"}}
      %{ash_agent: %{invocation_id: _}} -> {:ok, %{type: :automation, id: "invocation"}}
      _direct -> identity.principal_for(context.actor, Map.from_struct(context))
    end
  end
end
