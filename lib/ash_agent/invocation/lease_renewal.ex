# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Invocation.LeaseRenewal do
  @moduledoc """
  Keeps a claimed row's lease while its worker is making an outside call.

  An expired lease means the worker is gone: the row is then reconciled, or called again.
  A call may take longer than any lease chosen before it, so for as long as it is out a
  process beside the worker renews the lease, every third of it. The process ends with the
  worker, however the worker ends, and so does the lease.

  It says the worker is alive, not that the call will come back: an outside target keeps a
  timeout of its own. A renewal that fails is tried again at the next turn; one refused
  because the claim no longer holds the row is the last.
  """

  require Logger

  alias AshAgent.Invocation.Executor

  # How long the worker waits for a renewal in flight before it ends the process.
  @stop_after 5_000

  @doc "Starts renewing `claimed`'s lease, for the calling process. Nil when it has none to renew."
  @spec start(Ash.Resource.record(), keyword()) :: pid() | nil
  def start(claimed, opts) do
    case claimed.__metadata__[:lease_for] do
      lease_for when is_integer(lease_for) and lease_for > 0 ->
        worker = self()

        {:ok, pid} =
          Task.start(fn ->
            ref = Process.monitor(worker)
            loop(claimed, lease_for, opts, ref)
          end)

        pid

      _none ->
        nil
    end
  end

  @doc "Stops it, and returns once it has stopped, so no renewal races the row's completion."
  @spec stop(pid() | nil) :: :ok
  def stop(nil), do: :ok

  def stop(pid) do
    ref = Process.monitor(pid)
    send(pid, :stop)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      @stop_after ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        :ok
    end
  end

  defp loop(claimed, lease_for, opts, ref) do
    receive do
      :stop -> :ok
      {:DOWN, ^ref, :process, _worker, _reason} -> :ok
    after
      max(div(lease_for, 3), 1) ->
        if renew(claimed, lease_for, opts) != :lost, do: loop(claimed, lease_for, opts, ref)
    end
  end

  defp renew(claimed, lease_for, opts) do
    with {:error, error} <- Executor.renew(claimed, lease_for, opts) do
      not_renewed(claimed, AshAgent.Sealed.error(error, claimed.__struct__))
    end
  catch
    # An exit too: a database that did not answer in time is no reason to stop renewing.
    kind, reason ->
      not_renewed(claimed, "#{kind}: " <> AshAgent.Sealed.error(reason, claimed.__struct__))
  end

  defp not_renewed(claimed, why),
    do: Logger.warning("invocation #{claimed.id}: its lease was not renewed: " <> why)
end
