# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Changes.Start do
  @moduledoc """
  The `start` action's work.

  A live run pins the version the active release pins for the agent, when the host keeps
  releases and one does (`c:AshAgent.ReleaseManifest.agent_version/2`), and otherwise the
  agent's latest published version in the run's tenant (`latest_published` on the host's
  agent version resource). It refuses when there is none or when it has
  drifted (`AshAgent.AgentVersion.Definition.check_pinned/1`): a run never starts on a
  version whose tools are not the ones that were approved.

  A run that is not live may name the version to pin (`agent_version_id`), a draft
  included. Every `{{name}}` in the pinned version's instructions needs a value in the
  run's `variables`, or the run is refused: nothing starts, so no model is called.

  The host then names who the run executes as, from the actor and the version's
  publish-time authority (`c:AshAgent.ExecutionIdentity.run_principal/3`). That is also
  where it decides whether the actor may start this agent at all: a refusal is an
  `AshAgent.Invocation.NoPrincipal` (forbidden), and no run is written.

  ## A run under a mission

  A run that names a `mission_id` (the host's `AshAgent.Mission` resource, named in its
  `run` section) is bound to it first. The mission is read as the actor, its approval must
  still hold (`AshAgent.Mission.Approval.current?/1`), with a write scope something
  enforces (`AshAgent.Mission.Scope.problem/2`), and it must be for the agent asked
  for. The run then pins the mission's version (live or not, and whatever the release
  pins), takes the mission's `criteria_lock`, the digest of its approval
  (`approval_digest`: the run stops when the mission has another, see
  `AshAgent.Mission.Authority`), its subject when the run names none, and the earlier of
  the version's and the mission's deadlines. Last, it draws what is free of the mission's
  envelope (`AshAgent.Mission.Account`) as its own (`envelope`), and is refused when
  nothing is.

  ## A continuation

  `continue` (`AshAgent.Run.Changes.Continue`) starts a run through this change too, for the
  agent of the run it continues, and pins that run's version rather than the one the release
  or the latest publication names. Under a mission, the mission must still be for that
  version.

  The host is also told the run's `mode` (as `:mode` in the context it is given): a run
  that is not live may execute as someone else, such as an evaluation principal.

  The run's deadline is the version's `deadline` (in seconds) from now, and its token
  budget the version's `token_budget`. A run with no key gets a fresh one. Its first
  step is enqueued in the same transaction.

  ## The subject

  A run that names the record it is about (`subject_type` and `subject_id`, both or
  neither) gets that record read as the actor, in the run's tenant, before anything
  else: a record the actor cannot read is refused the same way as one that does not
  exist, so a run never learns more about a record than its starter could. The record
  is put in the changeset context as `ash_agent.subject`, where an invocation's
  `request` puts its subject, for the host's own changes on `start` (which run after
  this one): sealing the run's content under the subject's erasure scope is the host's
  choice, made there. `subject_type` is stored as the resource's module name.

  The version is read without authorization: it is the action's own bookkeeping, and
  whether the actor may start the agent is the host's answer above.
  """

  use Ash.Resource.Change

  alias AshAgent.AgentVersion.Definition
  alias AshAgent.Delegation.{Binding, Order}
  alias AshAgent.Invocation.NoPrincipal
  alias AshAgent.Mission.{Account, Scope}
  alias AshAgent.Mission.Info, as: MissionInfo
  alias AshAgent.Run.{Enqueue, Info, Subject}
  alias AshAgent.Sealed

  @impl true
  def change(changeset, _opts, context) do
    # Read now: a host that seals them has taken them by the time the version is pinned. A
    # function, so that a changeset shown in an error or a log does not show them.
    variables = Sealed.given(changeset, :variables) || %{}

    changeset
    |> Ash.Changeset.put_context(:ash_agent_variables, fn -> variables end)
    |> default_key()
    |> bind_mission(context)
    |> read_subject(context)
    |> Ash.Changeset.before_action(&pin(&1, context))
    |> Ash.Changeset.before_action(&draw/1)
    |> Ash.Changeset.after_action(&Enqueue.step/2)
  end

  defp default_key(changeset) do
    case Ash.Changeset.get_attribute(changeset, :run_key) do
      nil ->
        Ash.Changeset.force_change_attribute(changeset, :run_key, "run:" <> Ash.UUID.generate())

      _key ->
        changeset
    end
  end

  defp read_subject(changeset, context) do
    type = Ash.Changeset.get_attribute(changeset, :subject_type)
    id = Ash.Changeset.get_attribute(changeset, :subject_id)

    case Subject.read(type, id, Ash.Context.to_opts(context, tenant: changeset.tenant)) do
      {:ok, nil} ->
        changeset

      {:ok, %{__struct__: resource} = subject} ->
        changeset
        |> Ash.Changeset.force_change_attribute(:subject_type, inspect(resource))
        |> Ash.Changeset.set_context(%{ash_agent: %{subject: subject}})

      {:error, field, message} ->
        Ash.Changeset.add_error(changeset, field: field, message: message)
    end
  end

  defp pin(changeset, context) do
    key = agent_key(changeset)

    with {:ok, version} <- version(changeset, key),
         {:ok, version} <- Definition.check_pinned(version, draft?: not live?(changeset)),
         :ok <- variables(changeset, version),
         {:ok, principal} <- principal(changeset, version, context) do
      limits = stringify(version.limits || %{})
      mission = mission(changeset)

      Ash.Changeset.force_change_attributes(changeset, %{
        agent_key: version.key,
        agent_version_id: version.id,
        executing_principal: principal,
        budget_limit: limits["token_budget"],
        deadline_at: deadline(earliest(limits["deadline"], mission && mission.deadline))
      })
    else
      {:error, error} -> Ash.Changeset.add_error(changeset, error)
    end
  end

  defp live?(changeset), do: Ash.Changeset.get_attribute(changeset, :mode) == :live

  # The agent: the one asked for, or the one of the run being continued
  # (`AshAgent.Run.Changes.Continue`).
  defp agent_key(changeset) do
    case continued(changeset) do
      %{agent_key: key} -> key
      nil -> Ash.Changeset.get_argument(changeset, :agent)
    end
  end

  defp continued(changeset), do: changeset.context[:ash_agent_continue]

  defp version(changeset, key) do
    case {continued(changeset), mission(changeset),
          Ash.Changeset.get_argument(changeset, :agent_version_id)} do
      {%{} = run, mission, _ignored} -> continued_version(changeset, key, run, mission)
      {nil, nil, nil} -> current(changeset, key, changeset.context[:ash_agent_delegation])
      {nil, nil, id} -> named(changeset, key, id)
      {nil, mission, _ignored} -> mission_version(changeset, key, mission)
    end
  end

  # A continuation pins the version the run it continues was pinned to, whatever is published
  # or released since; under a mission, only while the mission is still for that version.
  defp continued_version(changeset, key, run, mission) do
    if mission && mission.agent_version_id != run.agent_version_id do
      {:error,
       Ash.Error.Changes.InvalidAttribute.exception(
         field: :mission_id,
         message: "the mission is now for another version of #{key}"
       )}
    else
      case changeset.resource
           |> Info.agent_version()
           |> Ash.get(run.agent_version_id,
             tenant: changeset.tenant,
             authorize?: false,
             not_found_error?: false
           ) do
        {:ok, %{key: ^key} = version} ->
          {:ok, version}

        _gone ->
          {:error,
           Ash.Error.Changes.InvalidArgument.exception(
             field: :run_id,
             message: "the version of #{key} the run was pinned to does not exist"
           )}
      end
    end
  end

  # --- the mission ----------------------------------------------------------

  # A run that names a mission is bound to it before anything else: the mission is read
  # as the actor (one the actor cannot read is refused like one that does not exist), its
  # approval must still hold, and it must be a mission for the agent asked for. The run
  # takes the mission's criteria lock and, when it names none, its subject; `pin` then pins
  # the mission's version and the earlier of the two deadlines, and `draw` takes its envelope.
  defp bind_mission(changeset, context) do
    case Ash.Changeset.get_attribute(changeset, :mission_id) do
      nil -> changeset
      id -> bind_mission(changeset, context, Info.mission(changeset.resource), id)
    end
  end

  defp bind_mission(changeset, _context, nil, _id) do
    Ash.Changeset.add_error(changeset,
      field: :mission_id,
      message: "this run resource names no mission resource"
    )
  end

  defp bind_mission(changeset, context, resource, id) do
    key = agent_key(changeset)

    case Ash.get(
           resource,
           id,
           Ash.Context.to_opts(context, tenant: changeset.tenant, not_found_error?: false)
         ) do
      {:ok, nil} ->
        Ash.Changeset.add_error(changeset, field: :mission_id, message: "no such mission")

      {:ok, mission} ->
        cond do
          not AshAgent.Mission.Approval.current?(mission) ->
            Ash.Changeset.add_error(changeset,
              field: :mission_id,
              message: "the mission is not approved, or its approval no longer holds"
            )

          problem = Scope.problem(mission.write_scope || %{}, MissionInfo.path_enforcer(resource)) ->
            Ash.Changeset.add_error(changeset,
              field: :mission_id,
              message: "the mission's write scope " <> problem
            )

          mission.agent_key != key ->
            Ash.Changeset.add_error(changeset,
              field: :mission_id,
              message: "the mission is for #{mission.agent_key}, not #{key}"
            )

          true ->
            changeset
            |> Ash.Changeset.set_context(%{ash_agent_mission: mission})
            |> Ash.Changeset.force_change_attributes(
              %{criteria_lock: mission.criteria_lock, approval_digest: mission.approval_digest}
              |> Map.merge(mission_subject(changeset, mission))
            )
        end

      {:error, error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end

  defp mission(changeset), do: changeset.context[:ash_agent_mission]

  defp mission_subject(changeset, mission) do
    if is_nil(Ash.Changeset.get_attribute(changeset, :subject_id)) and
         not is_nil(mission.subject_id),
       do: %{subject_type: mission.subject_type, subject_id: mission.subject_id},
       else: %{}
  end

  # What the mission's account has free is the run's envelope. Last before the insert, so a
  # start refused for anything else counts nothing.
  defp draw(changeset) do
    with true <- changeset.valid?,
         %{} = mission <- mission(changeset) do
      run_key = Ash.Changeset.get_attribute(changeset, :run_key)
      opts = [tenant: changeset.tenant, authorize?: false]

      case Account.draw(mission, changeset.resource, run_key, opts) do
        {:ok, envelope} ->
          Ash.Changeset.force_change_attribute(changeset, :envelope, envelope)

        {:refused, message} ->
          Ash.Changeset.add_error(changeset, field: :mission_id, message: message)

        {:error, error} ->
          Ash.Changeset.add_error(changeset, error)
      end
    else
      _invalid_or_no_mission -> changeset
    end
  end

  # The version the mission was approved for: a live run under a mission pins it even when
  # it is not the latest published one; `check_pinned` still refuses a draft for a live run.
  defp mission_version(changeset, key, mission) do
    case changeset.resource
         |> Info.agent_version()
         |> Ash.get(mission.agent_version_id,
           tenant: changeset.tenant,
           authorize?: false,
           not_found_error?: false
         ) do
      {:ok, %{key: ^key} = version} ->
        {:ok, version}

      _gone ->
        {:error,
         Ash.Error.Changes.InvalidAttribute.exception(
           field: :mission_id,
           message: "the mission's agent version of #{key} does not exist"
         )}
    end
  end

  defp earliest(nil, other), do: other
  defp earliest(one, nil), do: one
  defp earliest(one, other), do: min(one, other)

  # A run another one delegates to starts on the version that call was requested for, or not at
  # all (`AshAgent.Delegation.Binding`).
  defp current(changeset, key, %Order{agent_version_id: id}),
    do: Binding.pin(changeset.resource, key, id, changeset.tenant)

  defp current(changeset, key, _not_delegated) do
    if live?(changeset),
      do: live_version(changeset.resource, key, changeset.tenant),
      else: latest_published(changeset.resource, key, changeset.tenant)
  end

  @doc false
  # The version a live run of `key` starts on: what the active release pins, so a version
  # published after it is not live until a release promotes it, and otherwise the latest
  # published one. A run that is not live measures the latest published one (or names its own),
  # as it always did. An agent with no such version is an `InvalidArgument` on `:agent`.
  @spec live_version(Ash.Resource.t(), String.t(), term()) ::
          {:ok, Ash.Resource.record()} | {:error, term()}
  def live_version(resource, key, tenant) do
    case released(resource, key, tenant) do
      {:ok, nil} -> latest_published(resource, key, tenant)
      {:ok, id} -> pinned(resource, key, id, tenant)
      {:error, error} -> {:error, error}
    end
  end

  defp released(resource, key, tenant) do
    with invocation when not is_nil(invocation) <- Info.invocation(resource),
         module when not is_nil(module) <- AshAgent.Invocation.Info.release_manifest(invocation),
         true <- Code.ensure_loaded?(module) and function_exported?(module, :agent_version, 2) do
      module.agent_version(key, tenant)
    else
      _no_release -> {:ok, nil}
    end
  end

  defp pinned(resource, key, id, tenant) do
    case resource
         |> Info.agent_version()
         |> Ash.get(id, tenant: tenant, authorize?: false, not_found_error?: false) do
      {:ok, %{key: ^key} = version} ->
        {:ok, version}

      _gone ->
        {:error,
         Ash.Error.Changes.InvalidArgument.exception(
           field: :agent,
           message: "the active release pins a version of #{key} that does not exist"
         )}
    end
  end

  defp named(changeset, key, id) do
    if live?(changeset) do
      {:error,
       Ash.Error.Changes.InvalidArgument.exception(
         field: :agent_version_id,
         message: "only a run that is not live may name its version"
       )}
    else
      case changeset.resource
           |> Info.agent_version()
           |> Ash.get(id, tenant: changeset.tenant, authorize?: false, not_found_error?: false) do
        {:ok, %{key: ^key} = version} ->
          {:ok, version}

        {:ok, _other} ->
          {:error,
           Ash.Error.Changes.InvalidArgument.exception(
             field: :agent_version_id,
             message: "is not a version of #{key}"
           )}

        {:error, error} ->
          {:error, error}
      end
    end
  end

  defp variables(changeset, version) do
    values = changeset.context.ash_agent_variables.()

    case Definition.missing_variables(version.instructions, values) do
      [] ->
        :ok

      missing ->
        {:error,
         Ash.Error.Changes.InvalidAttribute.exception(
           field: :variables,
           message: "gives no value for #{Enum.join(missing, ", ")}"
         )}
    end
  end

  defp latest_published(resource, key, tenant) do
    resource
    |> Info.agent_version()
    |> Ash.Query.for_read(:latest_published, %{key: key}, tenant: tenant, authorize?: false)
    |> Ash.read_one()
    |> case do
      {:ok, nil} ->
        {:error,
         Ash.Error.Changes.InvalidArgument.exception(
           field: :agent,
           message: "no published version of #{key}"
         )}

      other ->
        other
    end
  end

  defp principal(changeset, version, context) do
    identity = Info.execution_identity(changeset.resource)

    if function_exported?(identity, :run_principal, 3) do
      context =
        context
        |> Map.from_struct()
        |> Map.put(:mode, Ash.Changeset.get_attribute(changeset, :mode))

      case identity.run_principal(context.actor, version, context) do
        {:ok, principal} -> {:ok, principal}
        {:error, reason} -> {:error, NoPrincipal.exception(reason: reason)}
      end
    else
      {:error,
       NoPrincipal.exception(
         reason: "#{inspect(identity)} does not implement run_principal/3, so no run can start"
       )}
    end
  end

  defp deadline(seconds) when is_integer(seconds),
    do: DateTime.add(DateTime.utc_now(), seconds, :second)

  defp deadline(_none), do: nil

  defp stringify(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)
end
