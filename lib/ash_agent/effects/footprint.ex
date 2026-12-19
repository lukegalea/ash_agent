# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Effects.Footprint do
  @moduledoc """
  The write footprint of an action: the resources it may write, and the action types it may
  run on each. A reviewer reads it ("updates Referral"), a test checks it, and the invocation
  executor reports a write outside it. It describes code. It is never a permission, and no
  write is ever refused because of it: who may write what is the host's policies' decision.

  ## What a footprint holds

  `derive/2` returns the union of

    * the action's own resource and action type;
    * the resources `manage_relationship` changes of the action can write, with each action
      type the options allow (the destination's create, update and destroy actions, and a
      join resource's);
    * the `edits` the effects declaration (`AshAgent.Effects`) lists, for what change modules,
      hooks and generic action implementations write through other actions.

  It does not derive the writes of inline signal listeners, nor database-level deletes and
  nilifications that foreign keys cause: declare them in `edits`. A write that does not go
  through an Ash action (a raw `Repo` call, SQL, a trigger) is outside what can be observed.

  ## Observing writes

  `observe/2` runs a function and returns the writes Ash made through actions in the calling
  process while it ran, read from Ash's own `[:ash, domain, :create | :update | :destroy]`
  telemetry (and the bulk forms). It sees only the calling process: work another process does
  is not seen. A write that fails validation is still a write that was attempted, and is
  listed.

  `check/4` and `assert_within!/4` compare what was observed with a footprint:

      AshAgent.Effects.Footprint.assert_within!(MyClinic.Referral, :submit, [MyClinic.Domain], fn ->
        MyClinic.submit_referral!(referral, actor: actor)
      end)

  The machinery of the host (its audit log, its lineage store) writes through Ash too. Pass
  those resources as `machinery:`; they are never reported.
  """

  alias Ash.Changeset.ManagedRelationshipHelpers, as: Managed
  alias AshAgent.Effects.{Effect, Info}

  @type write_type :: :create | :update | :destroy
  @type t :: %{optional(module()) => [write_type()]}
  @type write :: %{resource: module(), action: atom() | nil, type: write_type()}

  @events [:create, :update, :destroy, :bulk_create, :bulk_update, :bulk_destroy]

  @doc """
  The footprint of `action_name` on `resource`, as a map from resource to its sorted action
  types. An action with no declaration still has its own resource and type.
  """
  @spec derive(Ash.Resource.t(), atom()) :: t()
  def derive(resource, action_name) when is_atom(resource) and is_atom(action_name) do
    action = Ash.Resource.Info.action(resource, action_name)

    own =
      case action do
        %{type: type} when type in [:create, :update, :destroy] -> [{resource, type}]
        _other -> []
      end

    declared =
      case Info.effect(resource, action_name) do
        %Effect{edits: edits} -> for {res, types} <- edits, type <- types, do: {res, type}
        nil -> []
      end

    managed = if action, do: managed(resource, action), else: []

    own
    |> Enum.concat(managed)
    |> Enum.concat(declared)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {res, types} -> {res, types |> Enum.uniq() |> Enum.sort()} end)
  end

  @doc "Whether `footprint` covers a `type` write on `resource`."
  @spec permits?(t(), module(), write_type()) :: boolean()
  def permits?(footprint, resource, type), do: type in Map.get(footprint, resource, [])

  @doc """
  The observed `writes` that `footprint` does not cover, once those on the host's `machinery`
  resources are left out. Each appears once.
  """
  @spec undeclared(t(), [write()], [module()]) :: [write()]
  def undeclared(footprint, writes, machinery \\ []) do
    writes
    |> Enum.reject(&(&1.resource in machinery or permits?(footprint, &1.resource, &1.type)))
    |> Enum.uniq_by(&{&1.resource, &1.type})
  end

  @doc """
  Runs `fun` and returns `{result, writes}`: the writes Ash made through actions in this process
  while it ran, as `%{resource:, action:, type:}`, in order. `domains` are the domains whose
  actions are observed.
  """
  @spec observe([Ash.Domain.t()], (-> result)) :: {result, [write()]} when result: term()
  def observe(domains, fun) when is_function(fun, 0) do
    {result, writes} = with_observed(domains, fun, fn _writes -> :ok end)
    {result, writes}
  end

  @doc """
  Runs `fun` as `observe/2` does and returns `{result, undeclared}`, the writes outside the
  footprint of `action_name` on `resource`. Options: `machinery:`, resources never reported.
  """
  @spec check(Ash.Resource.t(), atom(), [Ash.Domain.t()], (-> result), keyword()) ::
          {result, [write()]}
        when result: term()
  def check(resource, action_name, domains, fun, opts \\ []) do
    {result, writes} = observe(domains, fun)
    {result, undeclared(derive(resource, action_name), writes, opts[:machinery] || [])}
  end

  @doc """
  Runs `fun`, returns its result, and raises `AshAgent.Effects.Footprint.Violation` when it
  wrote a resource, or an action type on one, that the footprint of `action_name` on
  `resource` does not cover. For tests and CI. Options as `check/5`.
  """
  @spec assert_within!(Ash.Resource.t(), atom(), [Ash.Domain.t()], (-> result), keyword()) ::
          result
        when result: term()
  def assert_within!(resource, action_name, domains, fun, opts \\ []) do
    case check(resource, action_name, domains, fun, opts) do
      {result, []} ->
        result

      {_result, undeclared} ->
        raise AshAgent.Effects.Footprint.Violation,
          target: {resource, action_name},
          writes: undeclared
    end
  end

  @doc """
  Runs `fun` for the invocation target `{resource, action_name}` and emits an
  `[:ash_agent, :footprint, :undeclared]` telemetry event for each write outside its footprint,
  with measurements `%{count: 1}` and metadata `target` (the target's name), `resource` and
  `action_type`. No value is carried, and the writes go ahead. The domains observed are the
  resource's domain and those of its OTP application.
  """
  @spec watch(Ash.Resource.t(), atom(), [module()], (-> result)) :: result when result: term()
  def watch(resource, action_name, machinery, fun) do
    footprint = derive(resource, action_name)
    name = "#{inspect(resource)}.#{action_name}"

    {result, _writes} =
      with_observed(domains(resource), fun, fn writes ->
        for write <- undeclared(footprint, writes, machinery) do
          :telemetry.execute(
            [:ash_agent, :footprint, :undeclared],
            %{count: 1},
            %{target: name, resource: write.resource, action_type: write.type}
          )
        end

        :ok
      end)

    result
  end

  @doc false
  def handle_event([:ash, domain, event, :start], _measurements, metadata, config) do
    if self() == config.owner do
      resource = metadata[:resource] || resolve(config.resources, domain, metadata)

      if resource do
        write = %{
          resource: resource,
          action: metadata[:action],
          type: type(resource, metadata[:action], event)
        }

        send(config.owner, {config.ref, write})
      end
    end

    :ok
  end

  defp with_observed(domains, fun, on_writes) do
    ref = make_ref()
    id = {__MODULE__, ref}
    domains = domains |> Enum.uniq() |> Enum.filter(&Code.ensure_loaded?/1)

    config = %{
      owner: self(),
      ref: ref,
      resources:
        for(
          domain <- domains,
          resource <- Ash.Domain.Info.resources(domain),
          into: %{},
          do:
            {{Ash.Domain.Info.short_name(domain), Ash.Resource.Info.short_name(resource)},
             resource}
        )
    }

    names =
      for domain <- domains,
          event <- @events,
          do: [:ash, Ash.Domain.Info.short_name(domain), event, :start]

    :ok = :telemetry.attach_many(id, names, &__MODULE__.handle_event/4, config)

    try do
      fun.()
    catch
      kind, reason ->
        stack = __STACKTRACE__
        :telemetry.detach(id)
        on_writes.(flush(ref))
        :erlang.raise(kind, reason, stack)
    else
      result ->
        :telemetry.detach(id)
        writes = flush(ref)
        on_writes.(writes)
        {result, writes}
    end
  end

  defp flush(ref, acc \\ []) do
    receive do
      {^ref, write} -> flush(ref, [write | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp resolve(resources, domain, metadata),
    do: Map.get(resources, {domain, metadata[:resource_short_name]})

  # The action's own type when it can be read: a soft-deleting destroy that runs as a bulk
  # update emits an update event, and it is still a destroy.
  defp type(resource, action_name, event) do
    case action_name && Ash.Resource.Info.action(resource, action_name) do
      %{type: type} when type in [:create, :update, :destroy] -> type
      _other -> type(event)
    end
  end

  defp type(event) when event in [:create, :bulk_create], do: :create
  defp type(event) when event in [:update, :bulk_update], do: :update
  defp type(event) when event in [:destroy, :bulk_destroy], do: :destroy

  defp domains(resource) do
    otp_domains =
      case Spark.otp_app(resource) do
        nil -> []
        app -> Ash.Info.domains(app)
      end

    Enum.reject([Ash.Resource.Info.domain(resource) | otp_domains], &is_nil/1)
  end

  # What the action's manage_relationship changes can write, from Ash's own reading of
  # their options.
  defp managed(resource, action) do
    action
    |> Map.get(:changes, [])
    |> Enum.flat_map(fn
      %{change: {Ash.Resource.Change.ManageRelationship, opts}} -> [opts]
      _other -> []
    end)
    |> Enum.flat_map(fn opts ->
      case Ash.Resource.Info.relationship(resource, opts[:relationship]) do
        nil -> []
        relationship -> managed_writes(relationship, opts[:opts] || [])
      end
    end)
  end

  defp managed_writes(relationship, opts) do
    opts =
      case opts[:type] do
        nil -> opts
        type -> Keyword.merge(Ash.Changeset.manage_relationship_opts(type), opts)
      end

    [
      Managed.on_match_destination_actions(opts, relationship),
      Managed.on_no_match_destination_actions(opts, relationship),
      Managed.on_missing_destination_actions(opts, relationship),
      Managed.on_lookup_update_action(opts, relationship)
    ]
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
    |> Enum.flat_map(&managed_write(relationship, &1))
  end

  defp managed_write(relationship, {:destination, name}),
    do: typed(relationship.destination, name)

  defp managed_write(relationship, {:join, name, _keys}),
    do: typed(Map.get(relationship, :through), name)

  defp managed_write(relationship, {:join, name}),
    do: typed(Map.get(relationship, :through), name)

  defp managed_write(_relationship, _other), do: []

  defp typed(nil, _name), do: []

  defp typed(resource, name) do
    case Ash.Resource.Info.action(resource, name) do
      %{type: type} when type in [:create, :update, :destroy] -> [{resource, type}]
      _other -> []
    end
  end
end
