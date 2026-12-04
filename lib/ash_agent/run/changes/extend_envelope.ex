# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Changes.ExtendEnvelope do
  @moduledoc """
  The `extend_envelope` action's work, after its filter on a mission run waiting on a
  limit: each meter of the run's `envelope` is raised by the amount given (a meter the
  mission does not set stays unset: it has no limit to raise), and the run is queued again.
  A claim then decides afresh whether it may step.
  """

  use Ash.Resource.Change

  alias AshAgent.Run.Enqueue

  @meters [
    prompt_tokens: "prompt_tokens",
    output_tokens: "output_tokens",
    tool_calls: "tool_calls"
  ]

  @impl true
  def change(changeset, _opts, _context) do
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
    |> Ash.Changeset.force_change_attributes(%{envelope: envelope, blocked_on: nil})
    |> Ash.Changeset.after_action(&Enqueue.step/2)
  end
end
