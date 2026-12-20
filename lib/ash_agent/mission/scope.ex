# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Scope do
  @moduledoc """
  A mission's write scope (`write_scope`), and what is inside it.

      %{"actions" => ["MyClinic.Records.CredentialCheck.record"], "paths" => ["reports/**"]}

    * `"actions"` names the targets a run of the mission may call. The package enforces it
      (`AshAgent.Mission.Authority`). A scope that names none allows none.
    * `"paths"` is for a host whose tools change files. The package cannot see what path a
      tool touches, so the host enforces it, and says with what (`path_enforcer` in the
      `mission` section). A host that names none cannot define or approve a mission with
      paths: a person would be approving a limit that nothing holds.

  An action declared `changes_access?: true` (`AshAgent.Effects`) is never inside a scope:
  a scope that names one is refused when the mission is defined or approved, and a call to
  one under a mission is `rejected` as outside the scope, so a scope written before the
  declaration existed is still held. `migrations/1` lists the actions of a scope declared
  `migration?: true`, which always ask a person.

  Two calls need no scope: a read answered inside the tool loop
  (`AshAgent.Run.Toolset.in_loop?/1`), and `delegate`, because the child it starts is held to
  the scope itself. Every other call is named or refused. A call that only reads but reaches
  outside is one of those: what it sends out is an effect.
  """

  alias AshAgent.Delegation.Child
  alias AshAgent.Invocation.Target
  alias AshAgent.Run.Toolset

  @keys ["actions", "paths"]

  @typedoc "A write scope; nil when the run has no mission, so nothing scopes it."
  @type t :: map() | nil

  @doc "Whether a run of `run_resource` held to `scope` may call the resolved `target`."
  @spec allows?(t(), Ash.Resource.t(), Target.t()) :: boolean()
  def allows?(nil, _run_resource, _target), do: true

  def allows?(scope, run_resource, target) do
    name = Target.name(target.resource, target.action.name)

    Toolset.in_loop?(target) or name == Child.target(run_resource) or
      (name in actions(scope) and not target.effect.changes_access?)
  end

  @doc """
  What is wrong with `scope` as a term a person could approve, or nil. `path_enforcer` is
  what the host names in its `mission` section.
  """
  @spec problem(term(), module() | nil) :: String.t() | nil
  def problem(scope, path_enforcer) when is_map(scope) do
    scope = Map.new(scope, fn {key, value} -> {to_string(key), value} end)

    cond do
      unknown = Enum.find(Map.keys(scope), &(&1 not in @keys)) ->
        "holds #{inspect(unknown)}, which nothing enforces: a scope has \"actions\" and \"paths\""

      key = Enum.find(@keys, &(not names?(Map.get(scope, &1, [])))) ->
        "#{inspect(key)} must be a list of strings"

      name = Enum.find(actions(scope), &Target.changes_access?/1) ->
        "names #{inspect(name)}, which changes who may do what: a mission is never approved to " <>
          "run it, so it cannot be part of a write scope"

      Map.get(scope, "paths", []) != [] and is_nil(path_enforcer) ->
        "holds \"paths\", which nothing enforces: name what does as `path_enforcer` in the " <>
          "mission resource's `mission` section"

      true ->
        nil
    end
  end

  def problem(_scope, _path_enforcer), do: "must be a map"

  @doc "The actions `scope` names that are migrations: each needs a person's approval when it is called."
  @spec migrations(t()) :: [String.t()]
  def migrations(scope), do: Enum.filter(actions(scope), &Target.migration?/1)

  defp actions(%{"actions" => actions}) when is_list(actions), do: actions
  defp actions(_none), do: []

  defp names?(names), do: is_list(names) and Enum.all?(names, &is_binary/1)
end
