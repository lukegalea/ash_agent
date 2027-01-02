# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Sealed.NameErrors do
  @moduledoc """
  On a host that encrypts content, names the errors of an action by their type when a trigger
  runs it (`AshAgent.Sealed.for_trigger?/1`). Anybody else who calls the action gets the error
  as it is. `AshAgent.Run` and `AshAgent.Invocation` put it on every write of their resources.
  """

  use Ash.Resource.Change

  alias AshAgent.Sealed

  @impl true
  def change(%{resource: resource} = changeset, _opts, _context) do
    if Sealed.for_trigger?(changeset) do
      # An error found while the changeset is built ends the action before any hook runs.
      %{changeset | errors: Enum.map(changeset.errors, &Sealed.name/1)}
      |> Ash.Changeset.handle_errors(handler(changeset.handle_errors))
      |> Ash.Changeset.around_transaction(fn changeset, callback ->
        Sealed.reported(resource, fn -> callback.(changeset) end)
      end)
    else
      changeset
    end
  end

  # An action that need not be atomic runs as above. In one that must be, there is no hook to
  # run, so its errors stay as they are.
  @impl true
  def atomic(%{action: action} = changeset, _opts, _context) do
    if Sealed.for_trigger?(changeset) and not Map.get(action, :require_atomic?, false),
      do: {:not_atomic, "its errors are named by their type"},
      else: :ok
  end

  defp handler(nil), do: fn _changeset, error -> Sealed.name(error) end

  # The action's own `error_handler` comes first.
  defp handler(own) do
    fn changeset, error ->
      case own.(changeset, error) do
        %Ash.Changeset{} = changeset -> changeset
        {%Ash.Changeset{} = changeset, error} -> {changeset, Sealed.name(error)}
        error -> Sealed.name(error)
      end
    end
  end
end
