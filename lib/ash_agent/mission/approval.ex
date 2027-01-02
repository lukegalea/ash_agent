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

  When the host records pins (`AshAgent.Mission.Pins`), they are bound too, under `"pins"`
  (`code_revision`, `policy_version`, `evaluator_suite`). The key is written only when one
  of them is set, so a mission without pins keeps the digest it had before they existed and
  approvals in flight when a host upgrades still hold. An approval no longer holds either
  when the host now answers other pins than the ones recorded (`current?/1`).

  When the mission bounds the agents its runs may delegate to (`admitted_agents`,
  `AshAgent.Mission.Admission`), the list is bound too, under `"admitted_agents"`, as the
  mission keeps it. The key is written only when the list is set, `[]` included, so a mission
  that bounds nothing keeps the digest it had before the list existed.

  When the mission names its own done-condition (`AshAgent.Mission.NamedCondition`), the name is
  bound too, under `"done_condition"`. The key is written only when it is set, so a mission
  that leaves its runs to the run resource's done-condition keeps the digest it had before the
  field existed. It says what decides that the work is done, so show it to the person who
  approves, beside the criteria.

  A change to any of them changes the digest, and an approval over an earlier digest no
  longer holds (`current?/1`). The fragment has no action that changes the write scope, the
  admitted agents, the done-condition or the agent version, but a host may add one: binding them here makes such
  a change stale the approval by construction, not by the absence of an action.
  """

  @doc "The digest an approval of `mission` binds (see the moduledoc)."
  @spec digest(map()) :: String.t()
  def digest(mission), do: mission |> bound() |> AshAgent.Digest.sha256_hex()

  @doc """
  The digest `approve` accepts for `mission` now: `digest/1` over the mission with the pins
  the host answers now (`AshAgent.Mission.Pins.current/1`) in place of those recorded. This
  is the digest to show a person before they approve.
  """
  @spec shown_digest(map()) :: String.t()
  def shown_digest(mission),
    do: mission |> struct!(AshAgent.Mission.Pins.current(mission)) |> digest()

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
    |> admitted(mission)
    |> done_condition(mission)
    |> pins(mission)
  end

  # The mission's done-condition, when it names one: a change to it changes what the
  # run's criterion checks are decided by, so the approval binds it. Written only when
  # set, so a mission that keeps the run's done-condition keeps the digest it had.
  defp done_condition(bound, mission) do
    case Map.get(mission, :done_condition) do
      nil -> bound
      name -> Map.put(bound, "done_condition", to_string(name))
    end
  end

  defp admitted(bound, mission) do
    case Map.get(mission, :admitted_agents) do
      nil ->
        bound

      admitted ->
        Map.put(bound, "admitted_agents", AshAgent.Mission.Admission.normalize(admitted))
    end
  end

  defp pins(bound, mission) do
    recorded = AshAgent.Mission.Pins.recorded(mission)

    if Enum.all?(recorded, fn {_key, value} -> is_nil(value) end),
      do: bound,
      else:
        Map.put(
          bound,
          "pins",
          Map.new(recorded, fn {key, value} -> {Atom.to_string(key), value} end)
        )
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
  digest its approval bound is the digest of what it holds now, the host's pins
  (`AshAgent.Mission.Pins`) are those it recorded, and its admitted agents are a list a
  person could approve (`AshAgent.Mission.Admission.problem/1`).
  """
  @spec current?(map()) :: boolean()
  def current?(%{status: :approved, approval_digest: bound} = mission) when is_binary(bound),
    do: bound == digest(mission) and pins_unmoved?(mission) and approvable_admitted?(mission)

  def current?(_mission), do: false

  # `digest/1` binds the list as `Admission.normalize/1` keeps it, which drops what no one could
  # approve: a list written to hold it after the approval must not read as the one approved.
  defp approvable_admitted?(mission),
    do: is_nil(AshAgent.Mission.Admission.problem(Map.get(mission, :admitted_agents)))

  defp pins_unmoved?(mission),
    do: AshAgent.Mission.Pins.current(mission) == AshAgent.Mission.Pins.recorded(mission)

  @doc false
  @spec new_key() :: String.t()
  def new_key, do: "mission:" <> Ash.UUID.generate()
end
