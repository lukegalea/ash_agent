# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Pins do
  @moduledoc """
  What a mission's runs are judged and governed by, as the host says it is now.

  A person approves a mission over its goal, envelope and scope. A reader of the approved
  mission also needs to know what its runs will be held to at that moment, and that is the
  host's knowledge, not the package's. The host names a module implementing this behaviour
  as `pins` in its `mission` section, and `c:current/1` answers three questions:

    * `code_revision`: the revision of the code the work starts from;
    * `policy_version`: the version of the policies the mission's calls are authorized under;
    * `evaluator_suite`: the version of the evaluator suite its criteria are checked with.

  A key the host does not know is `nil`, and a map may leave it out. The package computes
  none of them.

  `approve` records the answer in the mission's `code_revision`, `policy_version` and
  `evaluator_suite`. The approval binds them (`AshAgent.Mission.Approval`), and a run is
  held to them while it goes on: when the host's answer differs from what was recorded, the
  approval no longer holds (`AshAgent.Mission.Approval.current?/1`) and the mission needs a
  new approval. A host with no `pins` module records `nil` for all three and nothing is
  compared, as before.

  `c:current/1` is asked at every point an approval is checked, which includes each model
  call of a run, so it should answer from memory or a cheap read.
  """

  @keys [:code_revision, :policy_version, :evaluator_suite]

  @typedoc "The pins, with a key the host does not know `nil` or absent."
  @type t :: %{optional(:code_revision | :policy_version | :evaluator_suite) => String.t() | nil}

  @doc "What the host says is current for `mission` (a mission record, as read)."
  @callback current(mission :: map()) :: t()

  @doc "The three pin names."
  @spec keys() :: [atom()]
  def keys, do: @keys

  @doc """
  The pins the host answers for `mission`, as a map holding all three keys, `nil` where the
  host does not know one or has no `pins` module.
  """
  @spec current(map()) :: %{atom() => String.t() | nil}
  def current(mission) do
    answer =
      case AshAgent.Mission.Info.pins(mission.__struct__) do
        nil -> %{}
        module -> module.current(mission)
      end

    Map.new(@keys, &{&1, normalize(Map.get(answer, &1))})
  end

  @doc "The pins recorded on `mission`, as a map holding all three keys."
  @spec recorded(map()) :: %{atom() => String.t() | nil}
  def recorded(mission), do: Map.new(@keys, &{&1, Map.get(mission, &1)})

  defp normalize(nil), do: nil
  defp normalize(value) when is_binary(value), do: value
  defp normalize(value), do: to_string(value)
end
