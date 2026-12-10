# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.OpenLineageTest do
  @moduledoc false
  use AshAgent.DataCase, async: false

  require Ash.Query

  alias AshAgent.Invocation.Executor
  alias AshAgent.OpenLineage
  alias AshAgent.Run.Stepper
  alias AshAgent.Test.{Agents.CheckReader, Domain, ExecutionIdentity, ScriptedModel}
  alias AshAgent.Test.{Invocation, Run}

  @agent "clinic.check_reader"
  @record "AshAgent.Test.CredentialCheck.record"
  @read "AshAgent.Test.CredentialCheck.read"
  @input "SYNTHETIC: what is missing for clinician RN-1?"
  @output ~s({"missing": 0})

  setup do
    on_exit(fn ->
      Application.delete_env(:ash_agent, :open_lineage)
      Application.delete_env(:ash_agent, :open_lineage_run_facets)
      Application.delete_env(:ash_agent, :check_reader_output)
      ExecutionIdentity.restore()
    end)

    Application.delete_env(:ash_agent, :open_lineage)
    Application.delete_env(:ash_agent, :open_lineage_run_facets)
    ScriptedModel.script!([])
    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}
    ExecutionIdentity.grant_start(nurse.id, @agent)
    %{nurse: nurse}
  end

  # A fake emitter: the configured MFA hands every event to the test process.
  def emit(pid, event), do: send(pid, {:lineage, event})

  defp emitter!, do: Application.put_env(:ash_agent, :open_lineage, {__MODULE__, :emit, [self()]})

  defp machinery, do: [actor: %{id: "machinery"}]

  defp published! do
    CheckReader
    |> Domain.register_agent!()
    |> Domain.publish_agent_version!(%{})
  end

  defp start!(nurse) do
    published!()
    Domain.start_run!(@agent, @input, actor: nurse)
  end

  defp step(run), do: Stepper.step(Run, run.id, machinery())
  defp reload(run), do: Domain.get_run!(run.id)

  defp invocations(run) do
    Invocation
    |> Ash.Query.filter(run_id == ^run.id)
    |> Ash.read!()
  end

  defp execute!(row), do: {:ok, :succeeded} = Executor.execute(Invocation, row.id, machinery())

  defp tool_call(id, licence),
    do:
      {id, "credential_check_record",
       %{"input" => %{"licence_number" => licence, "clinician_name" => "SYNTHETIC Dana Reyes"}}}

  # Every event the fake emitter has received so far, oldest first.
  defp events(acc \\ []) do
    receive do
      {:lineage, event} -> events([event | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp only_event do
    assert [event] = events()
    event
  end

  # Nothing of the run's work may be in an event: no input, answer, instructions,
  # tool arguments, principal, tenant or subject.
  defp refute_content(event, values) do
    encoded = JSON.encode!(event)

    Enum.each(values, fn value ->
      refute encoded =~ value, "#{inspect(value)} leaked into the event"
    end)
  end

  defp structural_keys(event) do
    assert event |> Map.keys() |> Enum.sort() ==
             ~w(eventTime eventType inputs job outputs producer run schemaURL)

    assert event["run"] |> Map.keys() |> Enum.sort() == ["facets", "runId"]
    assert event["job"] |> Map.keys() |> Enum.sort() == ["facets", "name", "namespace"]
  end

  describe "with no emitter configured" do
    test "nothing is emitted, and every write still succeeds", %{nurse: nurse} do
      ScriptedModel.script!([{:text, @output}])
      run = start!(nurse)

      assert {:ok, :completed} = step(run)
      assert events() == []
      refute OpenLineage.configured?()
      assert OpenLineage.emit(%{"eventType" => "START"}) == :none
    end

    test "a host's own update action on the run resource is unchanged", %{nurse: nurse} do
      # This action is the host's, with the package's defaults: at least one action on
      # the run resource requires atomic execution unless every change supports it, and
      # an adapter that is off must not decide that for the host.
      run = start!(nurse)

      assert {:ok, updated} =
               Domain.get_run!(run.id)
               |> Ash.Changeset.for_update(:stamp_origin, %{origin: :assistant})
               |> Ash.update(machinery())

      assert updated.origin == :assistant
      assert events() == []
    end
  end

  describe "START" do
    test "a created run is a START named for the agent, with no content", %{nurse: nurse} do
      emitter!()
      run = start!(nurse)
      event = only_event()

      assert event["eventType"] == "START"
      assert event["run"]["runId"] == run.id
      assert event["run"]["facets"] == %{}
      assert event["job"] == %{"namespace" => "ash_agent", "name" => @agent, "facets" => %{}}
      assert event["inputs"] == [] and event["outputs"] == []
      assert event["schemaURL"] == OpenLineage.schema_url()
      assert event["producer"] == OpenLineage.producer()
      assert event["eventTime"] =~ ~r/^\d{4}-\d{2}-\d{2}T/

      structural_keys(event)
      refute_content(event, [@input, nurse.id])
    end

    test "a delegated child's START carries the parent run facet", %{nurse: nurse} do
      emitter!()
      parent = start!(nurse)
      parent_event = only_event()
      assert parent_event["run"]["facets"] == %{}

      # The invocation a parent run made, whose target starts the child.
      invitation =
        Domain.request_invocation!(
          %{
            target: @read,
            args: %{},
            invocation_key: "test:child-#{System.unique_integer([:positive])}",
            parent: %{run_id: parent.id, step_seq: 1, tool_call_id: "call_child"}
          },
          actor: nurse
        )

      clinician =
        Domain.register_clinician!(%{
          name: "SYNTHETIC Dana Reyes",
          license_number: "RN-#{System.unique_integer([:positive])}"
        })

      # A subject sets its own `ash_agent` context; the invocation lineage stays.
      child =
        Domain.start_run!(
          @agent,
          "SYNTHETIC: a child run",
          %{subject_type: "AshAgent.Test.Clinician", subject_id: clinician.id},
          actor: nurse,
          context: %{ash_agent: %{invocation_id: invitation.id}}
        )

      event = only_event()
      assert event["eventType"] == "START"
      assert event["run"]["runId"] == child.id

      assert %{"parent" => facet} = event["run"]["facets"]
      assert facet["run"] == %{"runId" => parent.id}
      # The parent job is the parent run's job, exactly as its own events name it,
      # never the invocation's target: one run must not appear under two job names.
      assert facet["job"] == %{
               "namespace" => parent_event["job"]["namespace"],
               "name" => parent_event["job"]["name"]
             }

      assert facet["job"]["name"] == @agent
      assert facet["_producer"] == OpenLineage.producer()

      refute_content(event, [
        "SYNTHETIC: a child run",
        "SYNTHETIC Dana Reyes",
        clinician.id,
        nurse.id
      ])
    end
  end

  describe "COMPLETE" do
    test "a completed run reports its recorded effects as datasets, by structural name",
         %{nurse: nurse} do
      emitter!()
      ScriptedModel.script!([{:tools, [tool_call("call_a", "RN-1")]}, {:text, @output}])
      run = start!(nurse)
      assert [%{"eventType" => "START"}] = events()

      assert {:ok, :waiting} = step(run)
      [invocation] = invocations(run)
      execute!(invocation)

      # A read the run requested: an input, not an effect it performed.
      read =
        Domain.request_invocation!(
          %{
            target: @read,
            args: %{},
            invocation_key: "test:read-#{System.unique_integer([:positive])}",
            parent: %{run_id: run.id, step_seq: 9, tool_call_id: "call_read"}
          },
          actor: nurse
        )

      execute!(read)
      assert events() == []

      assert {:ok, :completed} = step(reload(run))
      event = only_event()

      assert event["eventType"] == "COMPLETE"
      assert event["run"]["runId"] == run.id
      assert event["run"]["facets"] == %{}
      refute Map.has_key?(event, "errorMessage")

      assert [%{"namespace" => "ash_agent", "name" => @read, "facets" => %{}}] = event["inputs"]

      assert [%{"namespace" => "ash_agent", "name" => @record, "facets" => %{}}] =
               event["outputs"]

      structural_keys(event)
      refute_content(event, [@input, @output, "RN-1", "SYNTHETIC Dana Reyes", nurse.id])
    end
  end

  describe "FAIL" do
    test "a failed run is a FAIL with its failure class, never its error code", %{nurse: nurse} do
      emitter!()
      Application.put_env(:ash_agent, :check_reader_output, :integer)
      ScriptedModel.script!([{:text, "many"}, {:text, "still many"}])

      run = start!(nurse)
      assert [%{"eventType" => "START"}] = events()
      assert {:ok, :queued} = step(run)
      assert events() == []

      assert {:ok, :failed} = step(reload(run))
      event = only_event()

      assert event["eventType"] == "FAIL"
      assert event["errorMessage"] == "rejected"
      assert event["inputs"] == [] and event["outputs"] == []
      refute_content(event, ["many", "still many", nurse.id])
    end

    test "cancelling a run is one FAIL, and a tool call that never ran names no dataset",
         %{nurse: nurse} do
      emitter!()
      ScriptedModel.script!([{:tools, [tool_call("call_a", "RN-1")]}])

      run = start!(nurse)
      assert [%{"eventType" => "START"}] = events()
      assert {:ok, :waiting} = step(run)
      assert events() == []

      assert %{status: :cancelled} = Domain.request_run_cancel!(reload(run), actor: nurse)
      event = only_event()

      assert event["eventType"] == "FAIL"
      assert event["errorMessage"] == "cancelled"
      assert event["inputs"] == [] and event["outputs"] == []
    end
  end

  describe "an emitter" do
    test "may be a module with emit/1", %{nurse: nurse} do
      {:ok, sink} = AshAgent.OpenLineageTest.Sink.start(self())
      on_exit(fn -> if Process.alive?(sink), do: Agent.stop(sink) end)
      Application.put_env(:ash_agent, :open_lineage, AshAgent.OpenLineageTest.Sink)

      run = start!(nurse)
      assert [%{"eventType" => "START", "run" => %{"runId" => id}}] = events()
      assert id == run.id
    end

    test "that raises is logged and does not change the run's write", %{nurse: nurse} do
      Application.put_env(:ash_agent, :open_lineage, fn _event -> raise "emitter down" end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          run = start!(nurse)
          assert run.status == :queued
          assert events() == []
          assert OpenLineage.emit(%{"eventType" => "START"}) == :error
        end)

      assert log =~ "open lineage emitter raised"
    end

    test "that throws or exits is contained, and does not change the run's write", %{nurse: nurse} do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Application.put_env(:ash_agent, :open_lineage, fn _event -> throw(:sink_down) end)
          run = start!(nurse)
          assert run.status == :queued
          assert OpenLineage.emit(%{"eventType" => "START"}) == :error

          Application.put_env(:ash_agent, :open_lineage, fn _event -> exit(:sink_down) end)
          assert OpenLineage.emit(%{"eventType" => "START"}) == :error
          assert Domain.get_run!(run.id).status == :queued
        end)

      assert log =~ "open lineage emitter failed"
    end

    test "that is misconfigured is logged and drops the event" do
      Application.put_env(:ash_agent, :open_lineage, "not an emitter")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert OpenLineage.emit(%{"eventType" => "START"}) == :error
        end)

      assert log =~ "open lineage emitter is not a module, function or MFA"
    end
  end

  describe "datasets/1" do
    test "counts only effects that happened or may have, and splits them by direction" do
      rows = [
        %{target: @record, effects: %{"read_only" => false}, status: :succeeded},
        %{target: @record, effects: %{"read_only" => false}, status: :succeeded},
        %{target: @read, effects: %{"read_only" => true}, status: :dispatched},
        %{target: @read, effects: %{"read_only" => true}, status: :outcome_unknown},
        %{target: @record, effects: %{"read_only" => false}, status: :rejected},
        %{target: @read, effects: %{"read_only" => true}, status: :failed},
        %{target: @record, effects: %{"read_only" => false}, status: :ready}
      ]

      assert %{inputs: [input], outputs: [output]} = OpenLineage.datasets(rows)
      assert input["name"] == @read
      assert output["name"] == @record
    end
  end

  describe "host run facets" do
    test "a provider's facets are on START, COMPLETE and FAIL", %{nurse: nurse} do
      emitter!()

      Application.put_env(:ash_agent, :open_lineage_run_facets, fn _run ->
        %{"team" => %{"name" => "synthetic"}}
      end)

      ScriptedModel.script!([{:text, @output}])
      run = start!(nurse)
      start_event = only_event()
      assert start_event["eventType"] == "START"
      assert start_event["run"]["facets"]["team"] == %{"name" => "synthetic"}

      assert {:ok, :completed} = step(run)
      complete_event = only_event()
      assert complete_event["eventType"] == "COMPLETE"
      assert complete_event["run"]["facets"]["team"] == %{"name" => "synthetic"}

      # A run that fails carries them too.
      Application.put_env(:ash_agent, :check_reader_output, :integer)
      ScriptedModel.script!([{:text, "many"}, {:text, "still many"}])
      failed_run = start!(nurse)
      assert [%{"eventType" => "START"}] = events()
      assert {:ok, :queued} = step(failed_run)
      assert {:ok, :failed} = step(reload(failed_run))

      fail_event = only_event()
      assert fail_event["eventType"] == "FAIL"
      assert fail_event["run"]["facets"]["team"] == %{"name" => "synthetic"}
      refute_content(fail_event, ["many", "still many", nurse.id])
    end

    test "with no provider, events carry no host facets", %{nurse: nurse} do
      emitter!()
      ScriptedModel.script!([{:text, @output}])
      run = start!(nurse)
      assert only_event()["run"]["facets"] == %{}
      assert OpenLineage.run_facets(run) == %{}

      assert {:ok, :completed} = step(run)
      assert only_event()["run"]["facets"] == %{}
    end

    test "the package's parent facet wins a key clash with a provider's" do
      event =
        OpenLineage.event("START", %{id: "child-1", agent_key: @agent},
          parent: %{run_id: "parent-1", job_name: @agent},
          facets: %{"parent" => %{"run" => %{"runId" => "wrong"}}, "team" => %{"x" => "1"}}
        )

      assert event["run"]["facets"]["parent"]["run"] == %{"runId" => "parent-1"}
      assert event["run"]["facets"]["team"] == %{"x" => "1"}
    end

    test "a provider that raises still lets the event out", %{nurse: nurse} do
      emitter!()

      Application.put_env(:ash_agent, :open_lineage_run_facets, fn _run ->
        raise "facets down"
      end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          ScriptedModel.script!([{:text, @output}])
          run = start!(nurse)
          event = only_event()
          assert event["eventType"] == "START"
          assert event["run"]["facets"] == %{}
          assert run.status == :queued
        end)

      assert log =~ "open lineage run facets"
    end
  end

  describe "run_facets/1" do
    test "reads a module's run_facets/1, a pair and a function" do
      run = %{id: "run-1", agent_key: @agent}

      Application.put_env(:ash_agent, :open_lineage_run_facets, AshAgent.OpenLineageTest.Facets)
      assert OpenLineage.run_facets(run) == %{"team" => %{"name" => "synthetic"}}

      Application.put_env(
        :ash_agent,
        :open_lineage_run_facets,
        {AshAgent.OpenLineageTest.Facets, :pair}
      )

      assert OpenLineage.run_facets(run) == %{"pair" => true}

      Application.put_env(:ash_agent, :open_lineage_run_facets, fn _run -> %{"fun" => true} end)
      assert OpenLineage.run_facets(run) == %{"fun" => true}
    end

    test "a provider that fails, returns a non-map, or is misconfigured is logged and drops the facets" do
      run = %{id: "run-1", agent_key: @agent}

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          Application.put_env(:ash_agent, :open_lineage_run_facets, fn _ -> throw(:down) end)
          assert OpenLineage.run_facets(run) == %{}

          Application.put_env(:ash_agent, :open_lineage_run_facets, fn _ -> :not_a_map end)
          assert OpenLineage.run_facets(run) == %{}

          Application.put_env(:ash_agent, :open_lineage_run_facets, "not a provider")
          assert OpenLineage.run_facets(run) == %{}
        end)

      assert log =~ "open lineage run facets"
    end
  end
end

defmodule AshAgent.OpenLineageTest.Facets do
  @moduledoc false

  def run_facets(_run), do: %{"team" => %{"name" => "synthetic"}}
  def pair(_run), do: %{"pair" => true}
end

defmodule AshAgent.OpenLineageTest.Sink do
  @moduledoc false

  def start(pid), do: Agent.start_link(fn -> pid end, name: __MODULE__)

  def emit(event), do: send(Agent.get(__MODULE__, & &1), {:lineage, event})
end
