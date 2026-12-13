# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Delegation.Binding do
  @moduledoc """
  Which version of an agent a `delegate` call is for.

  A call names an agent. The version a live run of that agent would start on is looked up when
  the call is requested, and kept with the call as a precondition:

      %{
        "resource" => "MyClinic.Execution.AgentVersion",
        "id" => "8b0c…",
        "agent" => "clinic.helper",
        "version" => 3
      }

  So it is in what an approver is shown and in the digest an approval binds
  (`authorization_details` and `approval_digest`, `AshAgent.Invocation.Approval`), and it is
  there on a call that needs no approval too. Nobody can send it: `preconditions` is no input of
  any action.

  The child starts on that version or not at all. `AshAgent.Run.Changes.Start` looks the current
  one up again as it pins: when it is another one, or the version was withdrawn, the call is
  refused with a reason the model reads, and the model may ask again.
  """

  alias AshAgent.Delegation.{Child, Refusal}
  alias AshAgent.Invocation.Target
  alias AshAgent.Run.Changes.Start
  alias AshAgent.Run.Info

  @doc """
  The precondition a request of `target` with `inputs` (as `AshAgent.Invocation.Target.prepare/3`
  cast them) is bound to: one for a `delegate` call, none for any other.

  `{:refused, errors}` when the agent has no version a run could start on: the call is refused
  before anyone is asked to approve it.
  """
  @spec preconditions(Target.t(), map(), term()) ::
          {:ok, [map()]} | {:refused, [Target.error()]} | {:error, term()}
  def preconditions(%{resource: resource, action: %{name: :delegate}}, inputs, tenant) do
    if Child.adopted?(resource) do
      agent = inputs["agent"]

      case current(resource, agent, tenant) do
        {:ok, nil} ->
          {:refused, [%{path: "agent", message: "no published version of #{agent}"}]}

        {:ok, version} ->
          {:ok,
           [
             %{
               "resource" => name(resource),
               "id" => version.id,
               "agent" => version.key,
               "version" => version.version
             }
           ]}

        {:error, error} ->
          {:error, error}
      end
    else
      {:ok, []}
    end
  end

  def preconditions(_target, _inputs, _tenant), do: {:ok, []}

  @doc "The id of the version `invocation`, a `delegate` call for `agent`, is bound to, or nil."
  @spec version_id(Ash.Resource.record(), Ash.Resource.t(), String.t()) :: Ash.UUID.t() | nil
  def version_id(invocation, resource, agent) do
    name = name(resource)

    Enum.find_value(invocation.preconditions || [], fn
      %{"resource" => ^name, "agent" => ^agent, "id" => id} -> id
      _other -> nil
    end)
  end

  @doc "The version of `agent` with the id `id`, while it is the one a run would start on."
  @spec pin(Ash.Resource.t(), String.t(), Ash.UUID.t(), term()) ::
          {:ok, Ash.Resource.record()} | {:error, term()}
  def pin(resource, agent, id, tenant) do
    case current(resource, agent, tenant) do
      {:ok, %{id: ^id} = version} ->
        {:ok, version}

      {:ok, nil} ->
        {:error,
         Refusal.new(
           "the version of #{agent} this call was made for was withdrawn, and none is published"
         )}

      {:ok, _another} ->
        {:error,
         Refusal.new(
           "the version of #{agent} this call was made for is no longer the published one; " <>
             "call again to use the one that is"
         )}

      {:error, error} ->
        {:error, error}
    end
  end

  # What a live run would start on, but never one that is withdrawn, though a release still
  # names it: a run a person starts may have their word for it, and a delegation has not.
  defp current(resource, agent, tenant) do
    case Start.live_version(resource, agent, tenant) do
      {:ok, %{status: :published} = version} -> {:ok, version}
      {:ok, _withdrawn} -> {:ok, nil}
      {:error, %Ash.Error.Changes.InvalidArgument{field: :agent}} -> {:ok, nil}
      {:error, error} -> {:error, error}
    end
  end

  defp name(resource), do: resource |> Info.agent_version() |> inspect()
end
