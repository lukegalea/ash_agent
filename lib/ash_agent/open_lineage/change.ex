# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.OpenLineage.Change do
  @moduledoc false

  # The run's OpenLineage events, from the writes that move it: a create is a
  # `START`, and an update that takes the run from a live status to `completed`,
  # `failed` or `cancelled` is a `COMPLETE` or `FAIL`. Attached to the run
  # fragment's creates, and to each update action that can end a run; a budget
  # write or a claim that ends nothing emits nothing. With no emitter configured
  # the hook is not even attached, so a host that does not use this pays nothing.

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias AshAgent.OpenLineage
  alias AshAgent.Run.Info

  @final [:failed, :cancelled]

  @impl true
  def change(changeset, _opts, _context) do
    if OpenLineage.configured?() do
      Ash.Changeset.after_transaction(changeset, fn changeset, result ->
        # The adapter is optional and runs after the run's write has committed:
        # nothing it does — reading effects, reading a parent, building a name —
        # may fail the run. `emit/1` contains the emitter itself; this contains
        # everything that leads up to it.
        contained(fn -> emitted(changeset, result) end)
        result
      end)
    else
      changeset
    end
  end

  defp contained(fun) do
    fun.()
    :ok
  rescue
    error ->
      Logger.warning("open lineage event not emitted: #{inspect(error.__struct__)}")
      :error
  catch
    kind, _value ->
      Logger.warning("open lineage event not emitted: #{inspect(kind)}")
      :error
  end

  defp emitted(changeset, {:ok, run}) when not is_nil(run) do
    case transition(changeset, Map.get(run, :status)) do
      :start ->
        OpenLineage.emit(
          OpenLineage.start(run,
            parent: parent_of(changeset),
            facets: OpenLineage.run_facets(run)
          )
        )

      :complete ->
        OpenLineage.emit(
          OpenLineage.complete(
            run,
            datasets(run, changeset) ++ [facets: OpenLineage.run_facets(run)]
          )
        )

      :fail ->
        OpenLineage.emit(
          OpenLineage.fail(
            run,
            datasets(run, changeset) ++
              [error_message: error_message(run), facets: OpenLineage.run_facets(run)]
          )
        )

      nil ->
        :ok
    end
  end

  defp emitted(_changeset, _not_written), do: :ok

  # A create writes a new run, whatever the state machine's default status made
  # `changeset.data` look like: the event is the start of the run.
  defp transition(%{action_type: :create}, _status), do: :start

  defp transition(%{data: %{status: before}}, :completed) when before != :completed, do: :complete

  defp transition(%{data: %{status: before}}, status)
       when status in @final and before not in @final,
       do: :fail

  defp transition(_changeset, _status), do: nil

  # The run's recorded effects: the invocations it requested. Only a final write
  # reads them, and only an emitter configured at the write pays for it.
  defp datasets(run, changeset) do
    with resource when not is_nil(resource) <- Info.invocation(run.__struct__),
         {:ok, rows} <- read(resource, run, changeset) do
      %{inputs: inputs, outputs: outputs} = OpenLineage.datasets(rows)
      [inputs: inputs, outputs: outputs]
    else
      _none -> []
    end
  end

  defp read(resource, run, changeset) do
    resource
    |> Ash.Query.filter(run_id == ^run.id)
    |> Ash.Query.select([:target, :effects, :status])
    |> Ash.read(tenant: changeset.tenant, authorize?: false)
  rescue
    error ->
      Logger.warning(
        "agent run #{run.id}: open lineage could not read its effects: " <>
          inspect(error.__struct__)
      )

      {:error, :unreadable}
  end

  # A structural reason only: the failure class the package records, or the
  # status. Never an error code, which may carry a host's reason.
  defp error_message(%{status: :cancelled}), do: "cancelled"

  defp error_message(%{failure_class: class}) when is_atom(class) and not is_nil(class),
    do: Atom.to_string(class)

  defp error_message(%{status: status}), do: to_string(status)

  # A child run started by an invocation names that invocation in its start
  # context (`AshAgent.Invocation.Executor.context/1`, read by `AshAgent.Lineage`).
  # The invocation row's lineage carries the parent run; the parent run's own
  # `agent_key` is that run's job name, exactly as its own events spell it, so a
  # run never appears under two job names. The invocation's target is the work
  # the child belongs to, not a job this package ever names.
  defp parent_of(changeset) do
    with %{invocation_id: id} when is_binary(id) <- changeset.context[:ash_agent],
         resource when not is_nil(resource) <- Info.invocation(changeset.resource),
         {:ok, %{} = row} <- read_one(resource, id, changeset),
         run_id when is_binary(run_id) <- Map.get(row, :run_id),
         job_name when is_binary(job_name) <- job_of(changeset, run_id) do
      %{run_id: run_id, job_name: job_name}
    else
      _none -> nil
    end
  end

  # The parent run's job. A parent whose job cannot be read names no facet: a
  # facet pointing at a run under the wrong job is worse than none.
  defp job_of(changeset, run_id) do
    changeset.resource
    |> Ash.Query.filter(id == ^run_id)
    |> Ash.Query.select([:agent_key])
    |> Ash.read_one(tenant: changeset.tenant, authorize?: false)
    |> case do
      {:ok, %{agent_key: key}} when is_binary(key) -> key
      _none -> nil
    end
  rescue
    error ->
      Logger.warning("open lineage could not read a parent run: #{inspect(error.__struct__)}")

      nil
  end

  defp read_one(resource, id, changeset) do
    Ash.get(resource, id,
      tenant: changeset.tenant,
      authorize?: false,
      not_found_error?: false
    )
  rescue
    error ->
      Logger.warning(
        "open lineage could not read #{inspect(resource)}: #{inspect(error.__struct__)}"
      )

      {:error, :unreadable}
  end
end
