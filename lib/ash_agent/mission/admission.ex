# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Admission do
  @moduledoc """
  The agents a mission's runs may delegate to (`admitted_agents`), and whether one is admitted.

      [
        %{"key" => "clinic.reader"},
        %{"key" => "clinic.coder", "version_id" => "8b0c…"}
      ]

  Each entry names an agent key, and may pin the one version of it that is admitted. A
  `delegate` call (`AshAgent.Delegation`) is for the version of the agent that is published
  when it is asked for (`AshAgent.Delegation.Binding`): an entry without a pin admits whichever
  that is, an entry with one admits that version alone.

    * `nil` (the default) bounds nothing: a run may delegate to any published agent, as before
      the list existed.
    * `[]` admits no agent: no run of the mission, and no child of one, delegates at all.

  The list is the root run's mission's, for the whole tree: a child that delegates again is
  held to the same list as its root (`AshAgent.Mission.Authority.admitted_agents/2`). The
  mission's own agent is not admitted by being the mission's: name it when its runs may start
  another run of it.

  It bounds which agents a run may start, and nothing else. What a child may do once started
  is already bounded without it: it is held to the scope it was given, inside the mission's
  write scope, its grant counts against the mission's envelope through its parent, and it
  stands on its root's approval (`AshAgent.Delegation`, `AshAgent.Mission.Authority`).

  The list is part of what a person approves (`AshAgent.Mission.Approval`) and is set when the
  mission is defined, as the write scope is. An approval does not hold over a list a person
  could not approve (`problem/1`), however it came to be stored.

  An entry without a pin admits a version of its key published after the approval, with
  whatever instructions and tools that version has. Pin `"version_id"` when the approval must
  cover one version's instructions only; a pinned entry is refused once another version is
  published, until the mission is defined again with the new pin.
  """

  @typedoc "One admitted agent: its key, and the version pinned when only one is admitted."
  @type entry :: %{required(String.t()) => String.t()}

  @typedoc "What a mission admits: nil when it bounds nothing."
  @type t :: [entry()] | nil

  @keys ["key", "version_id"]

  @doc """
  Whether `admitted` admits a delegation to the agent `agent_key` at the version
  `version_id`. `nil` admits every agent; a key that is pinned admits only its pinned version.
  A list a person could not approve (`problem/1`) admits no agent: it is not read as the list
  it would be with its problem dropped.
  """
  @spec admits?(t() | term(), String.t(), Ash.UUID.t() | nil) :: boolean()
  def admits?(nil, _agent_key, _version_id), do: true

  def admits?(admitted, agent_key, version_id) do
    case entry(admitted, agent_key) do
      nil -> false
      %{"version_id" => pinned} -> pinned == version_id
      %{} -> true
    end
  end

  @doc """
  The entry of `admitted` for `agent_key`, or nil when it names none. A list a person could
  not approve (`problem/1`) names none.
  """
  @spec entry(t() | term(), String.t()) :: entry() | nil
  def entry(admitted, agent_key) do
    if is_list(admitted) and is_nil(problem(admitted)),
      do: admitted |> normalize() |> Enum.find(&(&1["key"] == agent_key))
  end

  @doc """
  `admitted` as the mission keeps it: string keys, no `"version_id"` where none is pinned,
  sorted by key. `nil` stays `nil`. Call it only on a list `problem/1` finds nothing wrong with.
  """
  @spec normalize(term()) :: t()
  def normalize(nil), do: nil

  def normalize(admitted) when is_list(admitted) do
    admitted
    |> Enum.map(&stringify/1)
    |> Enum.filter(&is_map/1)
    |> Enum.map(fn entry ->
      base = %{"key" => entry["key"]}

      case uuid(entry["version_id"]) do
        nil -> base
        version_id -> Map.put(base, "version_id", version_id)
      end
    end)
    |> Enum.sort_by(& &1["key"])
  end

  @doc "What is wrong with `admitted` as a term a person could approve, or nil."
  @spec problem(term()) :: String.t() | nil
  def problem(nil), do: nil

  def problem(admitted) when is_list(admitted) do
    entries = Enum.map(admitted, &stringify/1)

    cond do
      Enum.any?(entries, &(not is_map(&1))) ->
        "each entry must be a map with a \"key\""

      unknown = Enum.find_value(entries, &Enum.find(Map.keys(&1), fn key -> key not in @keys end)) ->
        "an entry holds #{inspect(unknown)}: an entry has \"key\" and, when it pins one, \"version_id\""

      Enum.any?(entries, &(not key?(&1["key"]))) ->
        "each entry's \"key\" must be an agent key, a string"

      entry = Enum.find(entries, &(not version_id?(&1["version_id"]))) ->
        "the \"version_id\" of #{entry["key"]} must be the id of an agent version"

      key = duplicate(entries) ->
        "names #{key} twice: an agent is admitted once, at one version or at any"

      true ->
        nil
    end
  end

  def problem(_admitted), do: "must be a list of agents, or nil to admit any published agent"

  defp stringify(entry) when is_map(entry),
    do: Map.new(entry, fn {key, value} -> {to_string(key), value} end)

  defp stringify(other), do: other

  defp key?(key), do: is_binary(key) and key != "" and byte_size(key) <= 255

  defp version_id?(nil), do: true
  defp version_id?(id), do: not is_nil(uuid(id))

  defp uuid(id) when is_binary(id) do
    case Ash.Type.cast_input(Ash.Type.UUID, id, []) do
      {:ok, uuid} when is_binary(uuid) -> uuid
      _not_one -> nil
    end
  end

  defp uuid(_id), do: nil

  defp duplicate(entries) do
    entries
    |> Enum.map(& &1["key"])
    |> Enum.frequencies()
    |> Enum.find_value(fn {key, count} -> if count > 1, do: key end)
  end
end
