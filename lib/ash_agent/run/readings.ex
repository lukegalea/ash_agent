# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Readings do
  @moduledoc """
  Gathers the recorded facts of runs, as the person asking, and reads them with
  `AshAgent.Run.Reading`.

      {:ok, readings} =
        AshAgent.Run.Readings.read([run.id],
          run: MyApp.Execution.Run,
          step: MyApp.Execution.Step,
          invocation: MyApp.Execution.Invocation,
          actor: actor,
          tenant: tenant
        )

      %{reading: :stalled, reasons: [%{code: :lease_expired} | _]} = readings[run.id]

  `AshAgent.Run.Reading.read/3` is pure: it takes facts. This module is the other half. It
  reads the runs asked for and every run in their trees, their last turns and their calls,
  and hands the facts to it. Nothing is written, and nothing is asked of a model.

  ## Options

    * `:run`, `:step`, `:invocation` (required): the host's resources for the three
      fragments. The run resource needs `AshAgent.Delegation` (`parent_run_id`, `root_run_id`)
      for a tree to be read; without those attributes a run is read alone.
    * `:actor`, `:tenant`: whose reading it is. `:actor` is required, `:tenant` defaults to nil.
    * `:limits`: seconds, `recent`, `pickup`, `recovery`, and `attempts` as a count. The
      defaults are `[recent: 120, pickup: 300, recovery: 180, attempts: 3]`. Say how long is
      too long for the sweeps of the host: `pickup` and `recovery` should be several of them.
    * `:tasks`: for a host whose calls wait on a person's decision as a task, a map from a
      call status to `{relationship, settled_states}`, for example
      `%{awaiting_approval: {:approval_task, [:completed, :cancelled]}}`. The relationship is
      loaded on the open calls, and `decided_at` is the task's `updated_at` once it is in a
      settled state. Default `%{}`: no call has a decided instant.
    * `:person`: the `effect_system` of a call that was handed on to a person. Default
      `"human_input"`.
    * `:child`: the `effect_system` of a call that was handed on to a child run, whose
      `effect_ref` is then the child's id. Default `"ash_agent.run"`.
    * `:reader`: a function from the actor to the id that owns the calls made for them, or nil.
      Default: the actor's `id`.
    * `:fields`: the names the host gave what the fragments leave to the base: `created` and
      `changed` (when a row was created and last written, on runs, steps and calls) and `owner`
      (who a call was made for). Default `[created: :created_on, changed: :modified_on,
      owner: :owner_id]`.
    * `:now`: the instant of the reading, default now.

  ## Whose reading it is

  Runs, journals and calls are read **as `:actor`, in `:tenant`**, through their own read
  actions and policies. A run that may not be read has no entry in the answer. A person needs a
  grant to read calls, and is shown the ones made for them without it.

  What is under a run that may be read is compared with what is there, read without
  authorization: where the two differ, the fact is given as `:unknown`, so a run whose calls or
  children the reader may not see reads `:not_known` and never as one that has none.

  When a person decided the task a call waits on, that is read without authorization too, and
  only that instant leaves here.

  ## What it costs

  A fixed number of queries for any number of runs, children and calls: the runs asked for,
  their trees, the last turns, the calls, and one for each kind of task a call waits on.
  """

  require Ash.Query

  alias AshAgent.Run.Reading

  @limits [recent: 120, pickup: 300, recovery: 180, attempts: 3]

  @open AshAgent.Invocation.open_statuses()

  # What the read of a run's facts needs, and nothing sealed.
  @run_fields [
    :id,
    :agent_key,
    :status,
    :blocked_on,
    :paused_at,
    :lease_expires_at,
    :claims_since_turn,
    :step_seq,
    :parent_run_id,
    :root_run_id
  ]

  @call_fields [
    :id,
    :run_id,
    :target,
    :status,
    :lease_expires_at,
    :next_attempt_at,
    :deadline_at,
    :approval_expires_at,
    :resolution_requested_at,
    :attempt_count,
    :approved_by_id,
    :resolved_by_id,
    :effect_system,
    :effect_ref
  ]

  @doc """
  The reading of each run in `ids` that `opts[:actor]` may read in `opts[:tenant]`, by id.
  """
  @spec read([Ash.UUID.t()], keyword()) ::
          {:ok, %{optional(Ash.UUID.t()) => Reading.t()}} | {:error, term()}
  def read(ids, opts) do
    ctx = context(opts)
    access = [actor: ctx.actor, tenant: ctx.tenant]

    with {:ok, asked} <-
           rows(ctx.run, [id: [in: ids]], [:id | tree_fields(ctx, [:root_run_id])], access),
         {:ok, facts} <-
           facts(ctx, Enum.uniq(Enum.map(asked, &(Map.get(&1, :root_run_id) || &1.id))), access) do
      {:ok,
       Map.new(asked, fn %{id: id} ->
         run = run(id, facts, ctx)

         {id,
          Reading.read(Map.put(run, :paused_above, paused_above(id, facts)), ctx.now, ctx.limits)}
       end)}
    end
  end

  defp context(opts) do
    %{
      tree?: not is_nil(Ash.Resource.Info.attribute(Keyword.fetch!(opts, :run), :root_run_id)),
      run: Keyword.fetch!(opts, :run),
      step: Keyword.fetch!(opts, :step),
      invocation: Keyword.fetch!(opts, :invocation),
      actor: Keyword.fetch!(opts, :actor),
      tenant: Keyword.get(opts, :tenant),
      fields:
        Keyword.merge(
          [created: :created_on, changed: :modified_on, owner: :owner_id],
          Keyword.get(opts, :fields, [])
        ),
      limits: Keyword.merge(@limits, Keyword.get(opts, :limits, [])),
      tasks: Keyword.get(opts, :tasks, %{}),
      person: Keyword.get(opts, :person, "human_input"),
      child: Keyword.get(opts, :child, "ash_agent.run"),
      reader: Keyword.get(opts, :reader, &owner/1),
      now: Keyword.get(opts, :now) || DateTime.utc_now()
    }
  end

  defp facts(_ctx, [], _access), do: {:ok, %{runs: %{}, tree: %{}, calls: %{}, turns: %{}}}

  defp facts(ctx, roots, access) do
    tree =
      if ctx.tree?,
        do: [or: [[id: [in: roots]], [root_run_id: [in: roots]]]],
        else: [id: [in: roots]]

    there = Keyword.put(Keyword.delete(access, :actor), :authorize?, false)

    run_fields =
      [ctx.fields[:created], ctx.fields[:changed] | tree_fields(ctx, @run_fields)]

    call_fields = [ctx.fields[:changed] | @call_fields] ++ owner_field(ctx)

    with {:ok, runs} <- rows(ctx.run, tree, run_fields, access),
         {:ok, all} <- rows(ctx.run, tree, [:id | tree_fields(ctx, [:parent_run_id])], there),
         of_tree = [run_id: [in: Enum.map(all, & &1.id)]],
         {:ok, turns} <- turns(ctx, of_tree, access),
         {:ok, granted} <- rows(ctx.invocation, of_tree, [:id], access),
         {:ok, calls} <- rows(ctx.invocation, of_tree, call_fields, there),
         {:ok, calls} <- decided(ctx, calls, there) do
      {:ok,
       %{
         runs: Map.new(runs, &{&1.id, &1}),
         tree: Map.new(all, &{&1.id, Map.get(&1, :parent_run_id)}),
         turns:
           Map.new(turns, &{&1.run_id, %{id: &1.id, at: Map.fetch!(&1, ctx.fields[:created])}}),
         calls: readable(calls, MapSet.new(granted, & &1.id), ctx)
       }}
    end
  end

  # The attributes of a run that say where it stands in a tree. A run resource without
  # `AshAgent.Delegation` has none, and is read alone.
  defp tree_fields(%{tree?: true}, fields), do: fields
  defp tree_fields(%{tree?: false}, fields), do: fields -- [:root_run_id, :parent_run_id]

  defp owner_field(%{invocation: invocation, fields: fields}) do
    if Ash.Resource.Info.attribute(invocation, fields[:owner]), do: [fields[:owner]], else: []
  end

  defp rows(resource, filter, fields, opts) do
    resource
    |> Ash.Query.for_read(:read, %{}, opts)
    |> Ash.Query.filter(^filter)
    |> Ash.Query.select(fields)
    |> Ash.read()
  end

  # The last turn of the model in each run's journal.
  defp turns(%{step: step, fields: fields}, of_tree, opts) do
    step
    |> Ash.Query.for_read(:read, %{}, opts)
    |> Ash.Query.filter(^of_tree)
    |> Ash.Query.filter(role == :assistant)
    |> Ash.Query.distinct([:run_id])
    |> Ash.Query.distinct_sort(seq: :desc)
    |> Ash.Query.select([:id, :run_id, fields[:created]])
    |> Ash.read()
  end

  # Each run's calls, or `:unknown` where one of them is neither granted to the reader nor made
  # for them.
  defp readable(calls, granted, %{actor: actor, reader: reader, fields: fields}) do
    reader = reader.(actor)
    owner = fields[:owner]

    for {run_id, calls} <- Enum.group_by(calls, & &1.run_id), into: %{} do
      read? = &(&1.id in granted or (reader != nil and Map.get(&1, owner) == reader))
      {run_id, if(Enum.all?(calls, read?), do: calls, else: :unknown)}
    end
  end

  defp owner(%{id: id}) when is_binary(id), do: id
  defp owner(_machinery), do: nil

  # The calls, with the instant a person settled what each waits for. One read for each kind of
  # task.
  defp decided(%{tasks: tasks}, calls, _opts) when map_size(tasks) == 0, do: {:ok, calls}

  defp decided(%{tasks: tasks}, calls, opts) do
    names = tasks |> Map.values() |> Enum.map(&elem(&1, 0))
    {open, ended} = Enum.split_with(calls, &(&1.status in @open))

    with {:ok, open} <- Ash.load(open, names, opts), do: {:ok, open ++ ended}
  end

  # --- a run's facts ---------------------------------------------------------

  defp run(id, %{runs: runs} = facts, ctx) do
    case Map.fetch(runs, id) do
      {:ok, run} -> run_facts(run, facts, ctx)
      :error -> %{id: id}
    end
  end

  defp run_facts(run, facts, ctx) do
    calls = Map.get(facts.calls, run.id, [])

    run
    |> Map.take(@run_fields)
    |> Map.merge(%{
      started_at: Map.fetch!(run, ctx.fields[:created]),
      changed_at: Map.fetch!(run, ctx.fields[:changed]),
      last_turn: last_turn(run, facts.turns[run.id]),
      last_call: last_call(calls, ctx),
      calls_changed_at: calls_changed_at(calls, ctx),
      calls: open_calls(calls, ctx),
      children: children(run.id, facts, ctx)
    })
  end

  # A journal begins with a turn of the model, so one that has entries and no turn is one the
  # reader may not read.
  defp last_turn(%{step_seq: 0}, nil), do: nil
  defp last_turn(_run, nil), do: :unknown
  defp last_turn(_run, turn), do: turn

  # The last call that succeeded by itself: not one a person settled, and not a question a
  # person answered.
  defp last_call(:unknown, _ctx), do: :unknown

  defp last_call(calls, %{person: person, fields: fields}) do
    changed = fields[:changed]

    calls
    |> Enum.filter(
      &(&1.status == :succeeded and is_nil(&1.resolved_by_id) and &1.effect_system != person)
    )
    |> case do
      [] ->
        nil

      done ->
        done
        |> Enum.max_by(&Map.fetch!(&1, changed), DateTime)
        |> then(&%{id: &1.id, at: Map.fetch!(&1, changed)})
    end
  end

  defp calls_changed_at(:unknown, _ctx), do: :unknown
  defp calls_changed_at([], _ctx), do: nil

  defp calls_changed_at(calls, %{fields: fields}),
    do: calls |> Enum.map(&Map.fetch!(&1, fields[:changed])) |> Enum.max(DateTime)

  defp open_calls(:unknown, _ctx), do: :unknown

  defp open_calls(calls, ctx) do
    for call <- calls, call.status in @open do
      call
      |> Map.take(@call_fields)
      |> Map.merge(%{
        approved?: not is_nil(call.approved_by_id),
        changed_at: Map.fetch!(call, ctx.fields[:changed]),
        decided_at: decided_at(call, ctx.tasks),
        for_person?: call.effect_system == ctx.person,
        child_id: if(call.effect_system == ctx.child, do: call.effect_ref)
      })
    end
  end

  defp decided_at(call, tasks) do
    with {:ok, {name, settled}} <- Map.fetch(tasks, call.status),
         %{status: status, updated_at: at} <- Map.fetch!(call, name),
         true <- status in settled do
      at
    else
      _nobody_yet -> nil
    end
  end

  # The runs `id` started: each as its own facts, and a run that may not be read as what is
  # known of it, which is that it is there.
  defp children(id, %{tree: tree} = facts, ctx) do
    for {child, ^id} <- tree, do: run(child, facts, ctx)
  end

  # The run above `id` that is paused, and holds it.
  defp paused_above(id, %{tree: tree, runs: runs} = facts) do
    case tree[id] do
      nil ->
        nil

      above ->
        case runs do
          %{^above => %{paused_at: nil}} -> paused_above(above, facts)
          %{^above => _paused} -> above
          _may_not_be_read -> :unknown
        end
    end
  end
end
