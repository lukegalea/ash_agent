# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Changes.CancelInvocations do
  @moduledoc """
  A run that ends without finishing (cancelled, or failed) cancels its tool calls that
  have not started: each of its invocations that is `requested`, `awaiting_approval`,
  `request_info` or `ready` gets `request_cancel`, in the same transaction. One that is executing,
  dispatched or of unknown outcome records the request and ends as its own rules say;
  one that finished is left as it is. Nothing done is undone: reversing an effect is a
  separate request, never a side effect of cancelling.

  The invocations are locked as they are read, in the order of their ids: one that a worker is
  claiming or completing at that moment is waited for, and then asked as that write left it. An
  update that matches no row would take the whole cancellation back. The lock comes after the
  run's own row is written, so a host that takes a lock of its own with every write (an audit
  log written in order) holds that one already: every write takes the host's lock first and the
  rows after it.

  The invocations are found and cancelled without authorization: the decision to stop
  the run was authorized on the run, and this is that decision's bookkeeping.
  """

  use Ash.Resource.Change

  require Ash.Query

  alias AshAgent.Run.Info

  @open AshAgent.Invocation.open_statuses()

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, run ->
      case cascade(changeset, run) do
        :ok -> {:ok, run}
        {:error, error} -> {:error, error}
      end
    end)
  end

  @doc "Requests the cancellation of every open invocation of `run`."
  @spec cascade(Ash.Changeset.t(), Ash.Resource.record()) :: :ok | {:error, term()}
  def cascade(changeset, run) do
    opts = [tenant: changeset.tenant, authorize?: false]

    changeset.resource
    |> Info.invocation()
    |> Ash.Query.filter(run_id == ^run.id and status in ^@open and is_nil(cancel_requested_at))
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.lock(:for_update)
    |> Ash.read(opts)
    |> case do
      {:ok, rows} -> Enum.reduce_while(rows, :ok, &cancel(&1, &2, opts))
      {:error, error} -> {:error, error}
    end
  end

  defp cancel(row, :ok, opts) do
    case row |> Ash.Changeset.for_update(:request_cancel, %{}, opts) |> Ash.update() do
      {:ok, _row} -> {:cont, :ok}
      {:error, error} -> {:halt, {:error, error}}
    end
  end
end
