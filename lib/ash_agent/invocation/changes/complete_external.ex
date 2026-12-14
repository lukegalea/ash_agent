# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Invocation.Changes.CompleteExternal do
  @moduledoc """
  Records the outcome of work done outside this application, learned from a callback,
  a `reconcile_with` lookup or a passed deadline (the `via` argument).

    * A `dispatched` or `outcome_unknown` row becomes `succeeded` or `failed`, with
      `reconciled_via`, `effect_observed_at` and, when given, the effect's reference. A
      succeeded outcome records `result` when given: what the work came back with, which
      a run's next step reads as the tool call's result. A failed outcome is recorded
      with `failure_class` (default `:permanent`) and no result.
    * A row that is already final is not changed: the callback is appended to its
      `evidence`, with when it arrived and what it said (never its `result`). One that
      says what is already there, whenever it arrives, adds nothing. A callback that
      contradicts the recorded outcome is how an operator finds out; it never rewrites it.
    * Any other row has no outside work to complete, and is refused.

  The update is filtered on the status, the lease epoch and the evidence it read, so of two
  callbacks for one row one is recorded and the other gets `StaleRecord`; read again, it is
  then late.
  """

  use Ash.Resource.Change

  require Ash.Expr

  @open [:dispatched, :outcome_unknown]
  @final [:succeeded, :failed, :rejected, :stale, :cancelled]

  @impl true
  def change(changeset, _opts, _context) do
    %{status: status, lease_epoch: epoch} = changeset.data
    arg = &Ash.Changeset.get_argument(changeset, &1)

    # A late callback leaves the status as it is, so the evidence it adds to is part of what
    # it read: the list only grows.
    known = length(changeset.data.evidence)

    changeset =
      Ash.Changeset.filter(
        changeset,
        Ash.Expr.expr(status == ^status and lease_epoch == ^epoch and length(evidence) == ^known)
      )

    cond do
      status in @open and arg.(:outcome) == :succeeded ->
        complete(changeset, :succeeded, arg)

      status in @open ->
        changeset |> without_result() |> complete(:failed, arg)

      status in @final ->
        changeset
        |> without_result()
        |> Ash.Changeset.force_change_attribute(
          :evidence,
          kept(changeset.data.evidence, evidence(arg))
        )

      true ->
        Ash.Changeset.add_error(changeset,
          field: :status,
          message: "is %{status}; it has no outside work to complete",
          vars: [status: status]
        )
    end
  end

  defp complete(changeset, outcome, arg) do
    observed =
      %{
        reconciled_via: arg.(:via),
        effect_observed_at: DateTime.utc_now(),
        lease_expires_at: nil,
        failure_class: if(outcome == :failed, do: arg.(:failure_class) || :permanent),
        error_code: if(outcome == :failed, do: arg.(:error_code))
      }
      |> put_present(:effect_ref, arg.(:effect_ref))
      |> put_present(:effect_system, arg.(:effect_system))

    changeset
    |> AshStateMachine.transition_state(outcome)
    |> Ash.Changeset.force_change_attributes(observed)
  end

  # A result is only ever the result of work that succeeded now. A host that encrypts
  # `result` at rest turns the accepted attribute into an argument it encrypts later in
  # the action, so both are dropped.
  defp without_result(changeset) do
    changeset
    |> Ash.Changeset.clear_change(:result)
    |> Ash.Changeset.force_delete_argument(:result)
  end

  # A provider sends a callback until it is answered, and may go on after.
  defp kept(evidence, new) do
    said = &Map.delete(&1, "at")
    if Enum.any?(evidence, &(said.(&1) == said.(new))), do: evidence, else: evidence ++ [new]
  end

  defp evidence(arg) do
    %{
      "at" => DateTime.to_iso8601(DateTime.utc_now()),
      "via" => arg.(:via),
      "outcome" => Atom.to_string(arg.(:outcome)),
      "effect_ref" => arg.(:effect_ref),
      "effect_system" => arg.(:effect_system),
      "error_code" => arg.(:error_code)
    }
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
