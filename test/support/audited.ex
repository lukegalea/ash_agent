# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Audited do
  @moduledoc """
  One lock taken with every write, as a host whose audit log is written in order has it: an
  update takes it just before its row is written, and a create once its row is. Off unless a
  test turns it on (`on/0`).
  """

  use Ash.Resource.Change

  alias AshAgent.Test.Repo

  @key 4_217

  def on, do: Application.put_env(:ash_agent, __MODULE__, true)
  def off, do: Application.delete_env(:ash_agent, __MODULE__)

  @doc "Waits for the lock and holds it until the enclosing transaction ends."
  def lock!, do: Repo.query!("SELECT pg_advisory_xact_lock($1)", [@key])

  @doc "Waits until `count` connections wait for the lock."
  def await_waiting!(count, attempts \\ 500) do
    %{rows: [[waiting]]} =
      Repo.query!(
        "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND objid = $1 AND NOT granted " <>
          "AND database = (SELECT oid FROM pg_database WHERE datname = current_database())",
        [@key]
      )

    cond do
      waiting >= count ->
        :ok

      attempts == 0 ->
        ExUnit.Assertions.flunk("#{waiting} of #{count} connections wait for the audit lock")

      # Polled: Postgres does not say when a connection starts to wait.
      true ->
        Process.sleep(10)
        await_waiting!(count, attempts - 1)
    end
  end

  @impl true
  def change(changeset, _opts, _context) do
    cond do
      not Application.get_env(:ash_agent, __MODULE__, false) ->
        changeset

      changeset.action_type == :create ->
        Ash.Changeset.after_action(changeset, &written/2, prepend?: true)

      true ->
        Ash.Changeset.before_action(changeset, &locked/1)
    end
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  defp written(_changeset, record) do
    lock!()
    {:ok, record}
  end

  defp locked(changeset) do
    lock!()
    changeset
  end
end
