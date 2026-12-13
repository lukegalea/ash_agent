# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.CommittedCase do
  @moduledoc """
  Case template for tests of what several connections do to the same rows: every process has a
  connection of its own, its transactions commit, and the tables are emptied afterwards.
  """

  use ExUnit.CaseTemplate

  alias AshAgent.Test.{Audited, Repo}
  alias Ecto.Adapters.SQL.Sandbox

  using do
    quote do
      import AshAgent.CommittedCase
      alias AshAgent.Test.Repo
    end
  end

  setup do
    Sandbox.mode(Repo, :auto)

    on_exit(fn ->
      Audited.off()
      empty!()
      Sandbox.mode(Repo, :manual)
    end)
  end

  defp empty! do
    %{rows: rows} =
      Repo.query!("""
      SELECT quote_ident(tablename) FROM pg_tables
      WHERE schemaname = 'public' AND tablename <> 'schema_migrations'
      """)

    Repo.query!("TRUNCATE #{Enum.map_join(rows, ", ", &hd/1)} CASCADE")
  end

  @doc "Runs `funs` at once, each in a process and on a connection of its own."
  def at_once(funs) do
    funs
    |> Enum.map(fn fun ->
      Task.async(fn ->
        receive do
          :go -> fun.()
        end
      end)
    end)
    |> tap(fn tasks -> Enum.each(tasks, &send(&1.pid, :go)) end)
    |> Task.await_many(30_000)
  end

  @doc """
  Runs `funs` so that each waits for the audit lock (`AshAgent.Test.Audited`) behind the one
  before it, and then lets them go: Postgres gives it to them in that order.
  """
  def in_turn(funs) do
    test = self()

    holder =
      Task.async(fn ->
        Repo.transaction(fn ->
          Audited.lock!()
          send(test, :audit_lock_held)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :audit_lock_held, 5_000

    tasks =
      for {fun, place} <- Enum.with_index(funs, 1) do
        task = Task.async(fun)
        Audited.await_waiting!(place)
        task
      end

    send(holder.pid, :release)
    {:ok, :ok} = Task.await(holder)
    Task.await_many(tasks, 30_000)
  end
end
