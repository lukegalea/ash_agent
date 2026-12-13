# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Delegating.Helpers do
  @moduledoc """
  Drives a tree of runs by hand: a step or an invocation at a time, with the scripted model, as
  a host's `:step` and `:execute` jobs would.
  """

  require Ash.Query

  alias AshAgent.Invocation.Executor
  alias AshAgent.Run.Stepper
  alias AshAgent.Test.Delegating.{Agents, Invocation, Run, Step}
  alias AshAgent.Test.{Domain, ExecutionIdentity}

  @agents [Agents.Lead, Agents.Helper, Agents.Coordinator, Agents.Reader]

  @doc "Publishes the delegation agents and returns a person who may start all of them."
  def clinic! do
    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}

    for agent <- @agents do
      agent |> Domain.register_agent!() |> Domain.publish_agent_version!(%{})
      ExecutionIdentity.grant_start(nurse.id, agent.__agent__().key)
    end

    nurse
  end

  @doc "The clinic the tests work in: the delegating resources are strict about their tenant."
  def clinic, do: "clinic-a"

  def opts, do: [actor: %{id: "machinery"}, tenant: clinic()]

  def lead!(nurse, inputs \\ %{}),
    do:
      Domain.start_delegating_run!("clinic.lead", "SYNTHETIC: check RN-1", inputs,
        actor: nurse,
        tenant: clinic()
      )

  def step(run), do: Stepper.step(Run, run.id, opts())
  def execute(invocation), do: Executor.execute(Invocation, invocation.id, opts())
  def reload(%resource{id: id}), do: Ash.get!(resource, id, tenant: clinic())

  def calls(run),
    do:
      Invocation
      |> Ash.Query.filter(run_id == ^run.id)
      |> Ash.Query.sort(inserted_order())
      |> Ash.read!(tenant: clinic())

  defp inserted_order, do: [step_seq: :asc, tool_call_id: :asc]

  def children(run),
    do:
      Run
      |> Ash.Query.filter(parent_run_id == ^run.id)
      |> Ash.Query.sort(:id)
      |> Ash.read!(tenant: clinic())

  def child(run), do: run |> children() |> List.first()

  def child_of(call),
    do: Run |> Ash.Query.filter(delegated_by_id == ^call.id) |> Ash.read_one!(tenant: clinic())

  def steps(run),
    do:
      Step
      |> Ash.Query.filter(run_id == ^run.id)
      |> Ash.Query.sort(:seq)
      |> Ash.read!(tenant: clinic())

  @doc "The tool result the model read for the call `id`, decoded."
  def told(run, id) do
    run
    |> steps()
    |> Enum.filter(&(&1.role == :tool))
    |> Enum.flat_map(&AshAi.Transcript.from_parts(&1.parts))
    |> Enum.find_value(fn message ->
      if message.tool_call_id == id,
        do: message.content |> Enum.map_join(& &1.text) |> Jason.decode!()
    end)
  end

  @doc "A scripted `delegate` call."
  def delegate(id, input \\ %{}),
    do:
      {id, "delegate",
       %{
         "input" =>
           Map.merge(
             %{
               "agent" => "clinic.helper",
               "task" => "SYNTHETIC: read the checks",
               "tools" => ["checks_in_run"]
             },
             input
           )
       }}

  def record(id, licence),
    do: {id, "credential_check_record", %{"input" => %{"licence_number" => licence}}}

  def look(id), do: {id, "checks_in_run", %{"input" => %{}}}

  @doc "A report as the model writes it."
  def report(fields \\ %{}),
    do: {:text, Jason.encode!(Map.merge(%{"summary" => "SYNTHETIC: all read"}, fields))}

  @doc "Has `parent` make the scripted calls it is about to make, and runs its first delegation."
  def delegated!(parent) do
    {:ok, :waiting} = step(parent)
    [call | _] = calls(parent)
    {:ok, :dispatched} = execute(call)
    {reload(call), child(parent)}
  end

  @doc "Has the scripted model ask `parent` for one delegation, and returns its finished call."
  def asked!(parent, input) do
    AshAgent.Test.ScriptedModel.script!([{:tools, [delegate("d1", input)]}])
    {:ok, :waiting} = step(parent)
    [call] = calls(parent)
    execute(call)
    reload(call)
  end

  @doc "Writes columns of a run behind the package's back."
  def set!(run, values) do
    set_row!("delegating_runs", run, values)
    reload(run)
  end

  @doc "Writes columns of a row of `table` behind the package's back."
  def set_row!(table, %{id: id}, values) do
    import Ecto.Query, only: [from: 2]

    {1, _} =
      AshAgent.Test.Repo.update_all(
        from(r in table, where: r.id == type(^id, Ecto.UUID)),
        set: values
      )

    :ok
  end

  def needs_step?(run), do: Ash.load!(reload(run), :needs_step, tenant: clinic()).needs_step

  @doc "Writes columns of an invocation behind the package's back."
  def set_call!(call, values) do
    set_row!("delegating_invocations", call, values)
    reload(call)
  end

  @doc "Deletes an invocation behind the package's back."
  def delete_call!(call) do
    import Ecto.Query, only: [from: 2]

    {1, _} =
      AshAgent.Test.Repo.delete_all(
        from(i in "delegating_invocations", where: i.id == type(^call.id, Ecto.UUID))
      )

    :ok
  end

  @doc "Runs a lifecycle action of a run or an invocation, as it stands now."
  def act(record, action, input \\ %{}),
    do: record |> reload() |> Ash.Changeset.for_update(action, input, opts()) |> Ash.update()

  @doc "A person's answer to a call that waits for one."
  def approve!(call) do
    input = %{outcome: :approved, decided_by_id: Ash.UUID.generate()}
    {:ok, approved} = act(call, :apply_decision, input)
    approved
  end

  def past, do: DateTime.add(DateTime.utc_now(), -60, :second)

  @doc "Takes steps of `run` until one does not queue it again."
  def steps!(run) do
    case step(run) do
      {:ok, :queued} -> steps!(run)
      {:ok, outcome} -> outcome
    end
  end
end
