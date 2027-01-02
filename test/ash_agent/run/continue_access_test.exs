# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.ContinueAccessTest do
  @moduledoc """
  What `continue` copies is read as the person who continues, on a host with read policies
  (`AshAgent.Test.Readings.Run`): what they may not read refuses it, and is never left out.
  """

  # Serial: the scripted model is one named process.
  use AshAgent.DataCase, async: false

  require Ash.Query

  alias AshAgent.Invocation.Executor
  alias AshAgent.Run.{Journal, Stepper}
  alias AshAgent.Test.{Agents.CheckReader, Domain, ExecutionIdentity, ScriptedModel}
  alias AshAgent.Test.Readings.{Invocation, Run, Step}

  @agent "clinic.check_reader"
  @machinery %{id: "machinery", role: :admin}
  @note "SYNTHETIC: check the expired ones too."

  setup do
    on_exit(&ExecutionIdentity.restore/0)
    nurse = %{id: "nurse-#{System.unique_integer([:positive])}", role: :member}
    ExecutionIdentity.grant_start(nurse.id, @agent)
    CheckReader |> Domain.register_agent!() |> Domain.publish_agent_version!(%{})
    %{nurse: nurse}
  end

  defp step(run), do: Stepper.step(Run, run.id, actor: @machinery)

  defp start!(nurse) do
    Run
    |> Ash.Changeset.for_create(:start, %{agent: @agent, input: "SYNTHETIC"}, actor: nurse)
    |> Ash.create!()
  end

  defp continue(run, actor) do
    Run
    |> Ash.Changeset.for_create(:continue, %{run_id: run.id, note: @note}, actor: actor)
    |> Ash.create()
  end

  defp steps(run) do
    Step
    |> Ash.Query.filter(run_id == ^run.id)
    |> Ash.Query.sort(seq: :asc)
    |> Ash.read!(authorize?: false)
  end

  defp refused(result) do
    assert {:error, error} = result
    assert [_only_the_run_continued] = Ash.read!(Run, authorize?: false)
    Exception.message(error)
  end

  describe "the journal" do
    setup %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      run = start!(nurse)
      assert {:ok, :completed} = step(run)
      %{run: run}
    end

    test "is copied whole for a person who may read it", %{nurse: nurse, run: run} do
      assert {:ok, next} = continue(run, nurse)
      assert [:user, :assistant, :user] = Enum.map(steps(next), & &1.role)
    end

    test "with one step hidden is not copied at all", %{nurse: nurse, run: run} do
      [answer] = steps(run)

      Ash.Seed.seed!(Step, %{run_id: run.id, seq: 2, role: :user, parts: []})
      Ash.Seed.update!(answer, %{visible?: false})

      assert {:ok, [_, _]} = Journal.steps(run, [])
      assert refused(continue(run, nurse)) =~ "you may not read all of its steps"
    end

    test "hidden whole is not copied either", %{nurse: nurse, run: run} do
      for step <- steps(run), do: Ash.Seed.update!(step, %{visible?: false})
      message = refused(continue(run, nurse))
      assert message =~ "you may not read all of its steps"
      refute message =~ "missing"
    end

    test "with a field of a step hidden is not copied either", %{nurse: nurse, run: run} do
      clerk = %{nurse | role: :clerk}
      assert :forbidden = Journal.steps_as(run, actor: clerk, authorize?: true)
      assert {:ok, [_]} = Journal.steps_as(run, actor: nurse, authorize?: true)
      assert refused(continue(run, clerk)) =~ "you may not read its variables"
    end
  end

  describe "the result of a call the run never read" do
    setup %{nurse: nurse} do
      input = %{"licence_number" => "RN-1", "clinician_name" => "SYNTHETIC Dana Reyes"}
      call = {"call_a", "credential_check_record", %{"input" => input}}
      ScriptedModel.script!([{:tools, [call]}])
      run = start!(nurse)
      assert {:ok, :waiting} = step(run)
      [row] = Ash.read!(Invocation, authorize?: false)
      assert {:ok, :succeeded} = Executor.execute(Invocation, row.id, actor: @machinery)
      Ash.Seed.update!(Ash.reload!(run), %{status: :failed, blocked_on: nil})
      %{run: run, row: Ash.reload!(row, authorize?: false)}
    end

    test "is copied for a person who may read the call", %{nurse: nurse, run: run, row: row} do
      Ash.Seed.update!(row, %{shared?: true})
      assert {:ok, next} = continue(run, nurse)
      assert [:user, :assistant, :tool, :user] = Enum.map(steps(next), & &1.role)
      assert inspect(Enum.map(steps(next), & &1.parts), limit: :infinity) =~ row.result["id"]
    end

    test "refuses the continuation of one who may not", %{nurse: nurse, run: run, row: row} do
      message = refused(continue(run, nurse))
      assert message =~ "you may not read the results of all its tool calls"
      refute message =~ row.result["id"]
    end
  end
end
