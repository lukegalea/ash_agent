# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Changes.Accept do
  @moduledoc """
  The `accept` action's work: a person accepts what a completed run did, bound to the digest
  of what they read (`AshAgent.Run`, "Accepting a run that completed").

  Accepting is a person-only act (`AshAgent.Mission.Person`): an automation principal, or an
  acceptance asked for from inside an agent's work, is refused. It records `accepted_digest`,
  `accepted_by` (the principal) and `accepted_at`, and writes nothing else of the run.

  What it is refused for is said from the run as it was read: it has not completed, or it is
  accepted already, or what it did can no longer be read (`AshAgent.Run.Journal.messages/2`, and
  its `output`): a host that seals a run's content and has destroyed the key leaves nothing a
  person could have read. The action's filter holds the same conditions against the run as it is when
  it is written, so of two acceptances at once the second matches no row and is refused as a
  stale record.
  """

  use Ash.Resource.Change

  alias AshAgent.Mission.Person
  alias AshAgent.Run.{Info, Journal}

  @impl true
  def change(changeset, _opts, context) do
    identity = Info.execution_identity(changeset.resource)

    changeset
    |> Ash.Changeset.before_action(fn changeset ->
      Person.require(changeset, identity, context, "accept a run", fn changeset, principal ->
        case readable(changeset.data, tenant: changeset.tenant) do
          :ok -> record(changeset, principal)
          {:error, error} -> Ash.Changeset.add_error(changeset, error)
        end
      end)
    end)
    |> refuse(changeset.data)
  end

  defp record(changeset, principal) do
    Ash.Changeset.force_change_attributes(changeset, %{
      accepted_digest: Ash.Changeset.get_argument(changeset, :digest),
      accepted_by: AshAgent.Digest.canonical(principal),
      accepted_at: DateTime.utc_now()
    })
  end

  # Read for the machinery: whether the content is still there, and not who may see it.
  defp readable(run, opts) do
    with {:ok, steps} <- Journal.steps(run, opts),
         {:ok, _messages} <- Journal.messages(Journal.value(run, :input, opts), steps),
         true <- output?(Journal.value(run, :output, opts)) do
      :ok
    else
      {:error, error} ->
        {:error, error}

      _unreadable ->
        {:error,
         Ash.Error.Changes.InvalidChanges.exception(
           message: "what the run did can no longer be read, so it cannot be accepted"
         )}
    end
  end

  # A map of the run's (`AshAgent.Run`), or nothing. What a host reads in the place of an erased
  # one is neither.
  defp output?(output), do: is_nil(output) or (is_map(output) and not is_struct(output))

  defp refuse(changeset, %{status: status}) when status != :completed do
    Ash.Changeset.add_error(changeset,
      field: :status,
      message: "only a completed run is accepted; this one is #{status}"
    )
  end

  defp refuse(changeset, %{accepted_at: %DateTime{}}) do
    Ash.Changeset.add_error(changeset,
      field: :accepted_at,
      message: "the run is accepted already; an acceptance is recorded once"
    )
  end

  defp refuse(changeset, _run), do: changeset
end
