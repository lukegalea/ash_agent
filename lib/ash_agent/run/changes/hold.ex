# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Changes.Hold do
  @moduledoc """
  The `pause` and `resume` actions' work, after their filter: sets or clears `paused_at`.

  Both are person-only acts (`AshAgent.Mission.Person`). What they are refused for is said
  from the run as it was read: it has finished, it is paused already, or it is neither paused
  nor parked (`AshAgent.Run.Changes.Resume` lifts a park).
  The action's filter holds the same conditions against the run as it is when it is
  written, so an act that lost to another is refused as a stale record and writes nothing.
  """

  use Ash.Resource.Change

  alias AshAgent.Mission.Person
  alias AshAgent.Run.Info

  @unfinished [:queued, :running, :waiting]

  @impl true
  def init(opts) do
    if opts[:act] in [:pause, :resume],
      do: {:ok, opts},
      else: {:error, "act must be :pause or :resume"}
  end

  @impl true
  def change(changeset, opts, context) do
    identity = Info.execution_identity(changeset.resource)
    act = opts[:act]

    changeset
    |> Ash.Changeset.before_action(fn changeset ->
      Person.require(changeset, identity, context, "#{act} a run", fn changeset, _person ->
        Ash.Changeset.force_change_attribute(changeset, :paused_at, paused_at(act))
      end)
    end)
    |> refuse(act, changeset.data)
  end

  defp paused_at(:pause), do: DateTime.utc_now()
  defp paused_at(:resume), do: nil

  defp refuse(changeset, act, %{status: status}) when status not in @unfinished do
    Ash.Changeset.add_error(changeset,
      field: :status,
      message: "the run is #{status}; only an unfinished run can be #{act}d"
    )
  end

  defp refuse(changeset, :pause, %{paused_at: %DateTime{}}),
    do:
      Ash.Changeset.add_error(changeset, field: :paused_at, message: "the run is paused already")

  defp refuse(changeset, :resume, %{paused_at: nil} = run) do
    if AshAgent.Run.Changes.Resume.parked?(run),
      do: changeset,
      else:
        Ash.Changeset.add_error(changeset, field: :paused_at, message: "the run is not paused")
  end

  defp refuse(changeset, _act, _run), do: changeset
end
