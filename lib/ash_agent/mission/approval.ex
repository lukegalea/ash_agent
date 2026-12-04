# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Approval do
  @moduledoc """
  What a person's approval of a mission binds, and whether it still holds.

  The approval binds `digest/1`: SHA-256 over the RFC 8785 canonical JSON
  (`AshAgent.Digest`) of the mission's goal, its criteria lock, its envelope, its write
  scope and the agent version its runs pin:

      %{
        "goal" => %{"item" => goal_item, "version" => goal_version, "criteria" => criteria},
        "criteria_lock" => criteria_lock,
        "envelope" => %{
          "prompt_tokens" => max_prompt_tokens,
          "output_tokens" => max_output_tokens,
          "tool_calls" => max_tool_calls,
          "deadline" => deadline
        },
        "write_scope" => write_scope,
        "agent" => %{"key" => agent_key, "version_id" => agent_version_id}
      }

  A change to any of them changes the digest, and an approval over an earlier digest no
  longer holds (`current?/1`). The fragment has no action that changes the write scope or
  the agent version, but a host may add one: binding them here makes such a change stale
  the approval by construction, not by the absence of an action.
  """

  @doc "The digest an approval of `mission` binds (see the moduledoc)."
  @spec digest(map()) :: String.t()
  def digest(mission), do: mission |> bound() |> AshAgent.Digest.sha256_hex()

  @doc "What the digest is computed over, as data (see the moduledoc)."
  @spec bound(map()) :: map()
  def bound(mission) do
    %{
      "goal" => %{
        "item" => mission.goal_item,
        "version" => mission.goal_version,
        "criteria" => mission.criteria || []
      },
      "criteria_lock" => mission.criteria_lock,
      "envelope" => envelope(mission),
      "write_scope" => mission.write_scope || %{},
      "agent" => %{"key" => mission.agent_key, "version_id" => mission.agent_version_id}
    }
  end

  @doc "The mission's envelope: its four meters, `nil` where it sets none."
  @spec envelope(map()) :: %{String.t() => non_neg_integer() | nil}
  def envelope(mission) do
    %{
      "prompt_tokens" => mission.max_prompt_tokens,
      "output_tokens" => mission.max_output_tokens,
      "tool_calls" => mission.max_tool_calls,
      "deadline" => mission.deadline
    }
  end

  @doc """
  Whether `mission` is approved and its approval still holds: it is `:approved`, and the
  digest its approval bound is the digest of what it holds now.
  """
  @spec current?(map()) :: boolean()
  def current?(%{status: :approved, approval_digest: bound} = mission) when is_binary(bound),
    do: bound == digest(mission)

  def current?(_mission), do: false

  @doc false
  @spec new_key() :: String.t()
  def new_key, do: "mission:" <> Ash.UUID.generate()
end
