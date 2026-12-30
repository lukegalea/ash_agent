# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Delegation.Changes.End do
  @moduledoc """
  What follows for a tree of runs when one of them ends, in the transaction that ends it. The
  run fragment attaches it to each action that can end a run (`claim_step`, `record_step`,
  `request_cancel`, `decide`); on a resource that does not delegate it does nothing.

  When the write takes the run to `completed`, `failed` or `cancelled`:

    1. before the run's own row is written, a child's grant is settled on its parent
       (`settle_grant`, with `AshAgent.Delegation.Grant.charge/3`), and what it was charged is
       recorded in its `delegation` as `"used"`;
    2. after it, a child's own calls that have not started are cancelled, and each unfinished
       child of the run is cancelled, which does all of this again one level down;
    3. a child's report, or how it ended, completes the invocation that waits for it, which wakes
       the parent.

  ## The order of locks

  Whatever writes two runs of a tree writes the upper one first, then the lower one, then the
  invocation between them. `delegate` does (the hold, the child, the dispatch), a cancellation
  does, and step 1 comes before the run's own row so that a child ending by itself does too. A
  parent being cancelled and its child finishing at the same moment therefore wait for each
  other in one order, and the second sees what the first did. The first write is an update,
  not a lock taken ahead of it, so a host that takes a lock of its own with every write takes
  it in the same place each time.

  ## When another write came first

  The settlement is written under the parent's `budget_lock`. When it matches no row, the whole
  write that ends the child is taken back as a stale record: nothing of it happened. A step
  then writes the same end again from the rows as they now stand (`AshAgent.Run.Stepper`); a
  person, or a host's job, that cancels a child asks again, as after any stale record.
  """

  use Ash.Resource.Change

  require Ash.Query

  alias AshAgent.Delegation.{Child, Grant, Report}
  alias AshAgent.Run.Changes.CancelInvocations
  alias AshAgent.Run.{Info, Journal}

  @final Child.final()

  @impl true
  def change(changeset, _opts, _context) do
    if Child.adopted?(changeset.resource) do
      changeset
      |> Ash.Changeset.before_action(&before/1)
      |> Ash.Changeset.after_action(&ended/2)
    else
      changeset
    end
  end

  defp before(changeset) do
    if ends?(changeset, Ash.Changeset.get_attribute(changeset, :status)) and
         Child.child?(changeset.data) do
      opts = [tenant: changeset.tenant, authorize?: false]

      case settle(changeset, opts) do
        {:ok, delegation} ->
          Ash.Changeset.force_change_attribute(changeset, :delegation, delegation)

        {:error, error} ->
          Ash.Changeset.add_error(changeset, error)
      end
    else
      changeset
    end
  end

  defp ends?(changeset, status), do: status in @final and changeset.data.status not in @final

  # What the run used is its row as this write leaves it. Its token budget is read again: it is
  # settled by writes of its own, which the step that ends the run may not have seen. A turn
  # whose worker died before counting its calls is in the journal, so the larger count holds,
  # up to what the run was given: the calls past that were refused, not made.
  defp settle(changeset, opts) do
    with {:ok, run} <- Ash.get(changeset.resource, changeset.data.id, opts),
         {:ok, called} <- Child.calls_made(run, opts) do
      calls = max(Ash.Changeset.get_attribute(changeset, :tool_call_count), called)

      run =
        Map.merge(run, %{
          prompt_tokens_used: Ash.Changeset.get_attribute(changeset, :prompt_tokens_used),
          cached_prompt_tokens_used:
            Ash.Changeset.get_attribute(changeset, :cached_prompt_tokens_used),
          output_tokens_used: Ash.Changeset.get_attribute(changeset, :output_tokens_used),
          tool_call_count: calls |> min(Child.call_limit(run)) |> max(0)
        })

      used = Grant.charge(run, Child.grant(run), DateTime.utc_now())

      with :ok <- settle(changeset.resource, run, used, opts),
           do: {:ok, Map.put(run.delegation || %{}, "used", used)}
    end
  end

  defp settle(resource, run, used, opts) do
    with {:ok, parent} when not is_nil(parent) <-
           Ash.get(resource, run.parent_run_id, Keyword.put(opts, :not_found_error?, false)),
         true <- is_map_key(parent.delegated["held"] || %{}, run.id),
         {:ok, _settled} <-
           parent
           |> Ash.Changeset.for_update(:settle_grant, %{child_id: run.id, used: used}, opts)
           |> Ash.update() do
      :ok
    else
      {:error, error} -> {:error, error}
      # The parent is gone, or the grant was settled already.
      _nothing_held -> :ok
    end
  end

  defp ended(changeset, run) do
    if ends?(changeset, run.status) do
      opts = [tenant: changeset.tenant, authorize?: false]

      with :ok <- own_calls(changeset, run),
           {:ok, cancelled} <- children(changeset, run, opts),
           :ok <- report(changeset.resource, run, opts) do
        if cancelled == 0, do: {:ok, run}, else: written(run, opts)
      end
    else
      {:ok, run}
    end
  end

  # A child ended by its claim may still have calls waiting for an approval.
  defp own_calls(changeset, run),
    do: if(Child.child?(run), do: CancelInvocations.cascade(changeset, run), else: :ok)

  # Locked in one order before any is written: the run above them is already written here.
  defp children(changeset, run, opts) do
    changeset.resource
    |> Ash.Query.filter(parent_run_id == ^run.id and status not in ^@final)
    |> Ash.Query.sort(id: :asc)
    |> Ash.Query.lock(:for_update)
    |> Ash.read(opts)
    |> case do
      {:ok, children} ->
        Enum.reduce_while(children, {:ok, 0}, fn child, {:ok, count} ->
          case child |> Ash.Changeset.for_update(:request_cancel, %{}, opts) |> Ash.update() do
            {:ok, _cancelled} -> {:cont, {:ok, count + 1}}
            {:error, error} -> {:halt, {:error, error}}
          end
        end)

      {:error, error} ->
        {:error, error}
    end
  end

  # Settling its children wrote the run again: what the caller gets is the row as it is now.
  defp written(run, opts) do
    with {:ok, fresh} <- Ash.get(run.__struct__, run.id, opts),
         do: {:ok, %{fresh | __metadata__: Map.merge(fresh.__metadata__, run.__metadata__)}}
  end

  # An invocation that is no longer waiting (its deadline passed first) keeps the outcome it has.
  defp report(resource, run, opts) do
    if Child.child?(run) do
      resource
      |> Info.invocation()
      |> Ash.Query.filter(id == ^run.delegated_by_id and status == :dispatched)
      |> Ash.Query.lock(:for_update)
      |> Ash.read_one(opts)
      |> case do
        {:ok, nil} -> :ok
        {:ok, invocation} -> complete(invocation, outcome(run, opts), opts)
        {:error, error} -> {:error, error}
      end
    else
      :ok
    end
  end

  defp outcome(run, opts) do
    output = if run.status == :completed, do: Journal.value(run, :output, opts)
    envelope = Report.envelope(run, output)

    if envelope["status"] == "succeeded" do
      %{outcome: :succeeded, result: envelope, via: "child_run"}
    else
      %{
        outcome: :failed,
        via: "child_run",
        failure_class: class(run),
        error_code: String.slice("child_#{envelope["status"]}: #{envelope["reason"]}", 0, 256)
      }
    end
  end

  # Never `:transient`: a host may run a transient failure again, and a delegation that started
  # a child is not run again.
  defp class(%{failure_class: class}) when class not in [nil, :transient], do: class
  defp class(_run), do: :permanent

  defp complete(invocation, input, opts) do
    case invocation
         |> Ash.Changeset.for_update(:complete_external, input, opts)
         |> Ash.update() do
      {:ok, _completed} -> :ok
      {:error, error} -> {:error, error}
    end
  end
end
