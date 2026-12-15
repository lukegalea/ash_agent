# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Changes.ExtendEnvelope do
  @moduledoc """
  The `extend_envelope` action's work, after its filter on a mission run waiting on a
  limit: each meter of the run's `envelope` is raised by the amount given (a meter the
  mission does not set stays unset: it has no limit to raise), and the run is queued again.
  A claim then decides afresh whether it may step.

  Extending is a person-only act (`AshAgent.Mission.Person`), like approving the mission:
  an automation principal, or an extension asked for from inside an agent's work, is
  refused, so an agent cannot raise its own budget.

  The mission's approval is not re-bound. It binds the envelope the person approved for the
  mission's runs together, and that stays as approved: an extension raises this one run's
  meters only, and what the run uses of it is counted as spent (`AshAgent.Mission.Account`). Each extension is its own act of record instead, appended to the run's
  `envelope` under `"extensions"` (who, when, and by how much), so the run shows every
  meter raised beyond the approved envelope and by whom.
  """

  use Ash.Resource.Change

  alias AshAgent.Mission.Person
  alias AshAgent.Run.{Enqueue, Info}

  @meters [
    prompt_tokens: "prompt_tokens",
    output_tokens: "output_tokens",
    tool_calls: "tool_calls"
  ]

  @impl true
  def change(changeset, _opts, context) do
    identity = Info.execution_identity(changeset.resource)

    raised =
      for {argument, meter} <- @meters,
          by = Ash.Changeset.get_argument(changeset, argument) || 0,
          by > 0,
          into: %{},
          do: {meter, by}

    envelope =
      Enum.reduce(@meters, changeset.data.envelope || %{}, fn {argument, meter}, envelope ->
        by = Ash.Changeset.get_argument(changeset, argument) || 0

        case envelope do
          %{^meter => limit} when is_integer(limit) -> Map.put(envelope, meter, limit + by)
          _unset -> envelope
        end
      end)

    changeset
    |> AshStateMachine.transition_state(:queued)
    |> Ash.Changeset.force_change_attributes(%{blocked_on: nil})
    |> Ash.Changeset.before_action(fn changeset ->
      act = "extend a run's envelope"
      Person.require(changeset, identity, context, act, &record(&1, &2, envelope, raised))
    end)
    |> Ash.Changeset.after_action(&Enqueue.step/2)
  end

  # Each extension is its own act of record on the run's envelope (see the moduledoc).
  defp record(changeset, principal, envelope, raised) do
    extension = %{
      "by" => AshAgent.Digest.canonical(principal),
      "at" => DateTime.to_iso8601(DateTime.utc_now()),
      "raised" => raised
    }

    envelope = Map.update(envelope, "extensions", [extension], &(&1 ++ [extension]))
    Ash.Changeset.force_change_attribute(changeset, :envelope, envelope)
  end
end
