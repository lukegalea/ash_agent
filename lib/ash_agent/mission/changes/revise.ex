# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Changes.Revise do
  @moduledoc """
  The `revise` action's work: a change to the goal, the criteria lock or the envelope that
  changes the digest an approval binds (`AshAgent.Mission.Approval.digest/1`) returns the
  mission to `:draft` and clears its approval and the pins it recorded, so it needs approving again. A revision
  that leaves the digest as it was keeps the approval.
  """

  use Ash.Resource.Change

  alias AshAgent.Mission.Approval

  @fields [
    :goal_item,
    :goal_version,
    :criteria,
    :criteria_lock,
    :max_prompt_tokens,
    :max_output_tokens,
    :max_tool_calls,
    :deadline
  ]

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      revised =
        Enum.reduce(@fields, changeset.data, fn field, mission ->
          Map.put(mission, field, Ash.Changeset.get_attribute(changeset, field))
        end)

      if Approval.digest(revised) == Approval.digest(changeset.data) do
        changeset
      else
        Ash.Changeset.force_change_attributes(changeset, %{
          status: :draft,
          approved_by: nil,
          approved_at: nil,
          approval_digest: nil,
          code_revision: nil,
          policy_version: nil,
          evaluator_suite: nil
        })
      end
    end)
  end
end
