# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Delegation.BindingTest do
  @moduledoc """
  A `delegate` call is for one version of the agent it names: the one that was published when it
  was asked for. A child starts on that version, or no child starts.
  """

  use AshAgent.DataCase, async: false

  import AshAgent.Test.Refusal

  import AshAgent.Test.Delegating.Helpers

  alias AshAgent.Delegation.Binding
  alias AshAgent.Digest
  alias AshAgent.Run.Stepper
  alias AshAgent.Test.Delegating.{Agents, Invocation, ReviewedRun, Run}
  alias AshAgent.Test.{Domain, ExecutionIdentity, ReleaseManifest, ScriptedModel}

  @helper "clinic.helper"

  setup do
    on_exit(fn ->
      ExecutionIdentity.restore()
      ReleaseManifest.clear()
    end)

    nurse = clinic!()
    %{nurse: nurse, run: lead!(nurse), bound: Domain.latest_published_agent_version!(@helper)}
  end

  # Asked for, and not run yet.
  defp asked_only!(run, input \\ %{}) do
    ScriptedModel.script!([{:tools, [delegate("d1", input)]}])
    {:ok, :waiting} = step(run)
    [call] = calls(run)
    call
  end

  # The same agent, with other instructions.
  defp draft!(version) do
    Domain.create_agent_draft!(%{
      key: version.key,
      instructions: "SYNTHETIC: do something else",
      model_profile: version.model_profile,
      toolset: version.toolset,
      limits: version.limits,
      output_type: version.output_type
    })
  end

  defp publish_another!(version), do: version |> draft!() |> Domain.publish_agent_version!(%{})

  defp assert_refused(run, call, message) do
    assert {:ok, :failed} = execute(call)
    call = reload(call)
    assert call.failure_class == :business
    assert why(call) =~ message
    assert children(run) == []
    assert reload(run).delegated == %{}

    ScriptedModel.script!([{:text, "SYNTHETIC: I do it myself"}])
    assert {:ok, :completed} = Stepper.step(run.__struct__, run.id, opts())
    assert %{"error" => "not run: failed", "code" => "delegation_refused"} = told(run, "d1")
  end

  test "the call names the version, and the child starts on it", %{run: run, bound: bound} do
    call = asked_only!(run)

    assert call.preconditions == [
             %{
               "resource" => "AshAgent.Test.AgentVersion",
               "id" => bound.id,
               "agent" => @helper,
               "version" => 1
             }
           ]

    # A draft is not a version anyone can start.
    draft!(bound)
    assert {:ok, :dispatched} = execute(call)
    assert child(run).agent_version_id == bound.id
  end

  test "another version published since: refused, and asking again uses it", %{
    run: run,
    nurse: nurse,
    bound: bound
  } do
    call = asked_only!(run)
    newer = publish_another!(bound)
    assert_refused(run, call, "is no longer the published one; call again")

    again = lead!(nurse)
    assert asked!(again, %{}).status == :dispatched
    assert child(again).agent_version_id == newer.id
  end

  test "withdrawn since, with no other: refused", %{run: run, bound: bound} do
    call = asked_only!(run)
    Domain.retire_agent_version!(bound)
    assert_refused(run, call, "was withdrawn, and none is published")
  end

  test "a newer one withdrawn again leaves the first withdrawn too: refused", %{
    run: run,
    bound: bound
  } do
    call = asked_only!(run)
    bound |> publish_another!() |> Domain.retire_agent_version!()
    assert_refused(run, call, "was withdrawn, and none is published")
  end

  test "an agent nobody published is refused when it is asked for, with the reason", %{run: run} do
    call = asked_only!(run, %{"agent" => "clinic.nobody"})
    assert {call.status, call.error_code} == {:rejected, "invalid_request"}

    assert call.rejection_details["errors"] == [
             %{"path" => "agent", "message" => "no published version of clinic.nobody"}
           ]

    ScriptedModel.script!([{:text, "SYNTHETIC: I do it myself"}])
    assert {:ok, :completed} = step(run)
    assert %{"errors" => [%{"message" => "no published version" <> _}]} = told(run, "d1")
    assert children(run) == []
  end

  test "where a release pins the agent, the released version is the one", %{
    run: run,
    bound: bound
  } do
    # A published candidate, and the version that is live.
    candidate = bound |> draft!()
    set_row!("agent_versions", candidate, status: "published")
    ReleaseManifest.pin_agent(@helper, bound.id)

    call = asked_only!(run)
    assert Binding.version_id(call, Run, @helper) == bound.id

    # Promoted between the call and its run.
    ReleaseManifest.pin_agent(@helper, candidate.id)
    assert_refused(run, call, "is no longer the published one")
  end

  test "a version a release still names is not given to a child once it is withdrawn", %{
    run: run,
    bound: bound
  } do
    ReleaseManifest.pin_agent(@helper, bound.id)
    call = asked_only!(run)
    Domain.retire_agent_version!(bound)
    assert_refused(run, call, "was withdrawn")
  end

  test "a call that carries no version, or another agent's, starts nothing", %{
    nurse: nurse,
    bound: bound
  } do
    entry = %{"resource" => "AshAgent.Test.AgentVersion", "id" => bound.id, "version" => 1}

    for broken <- [
          [],
          [entry],
          [Map.put(entry, "agent", "clinic.reader")],
          [Map.merge(entry, %{"agent" => @helper, "resource" => "AshAgent.Test.Run"})]
        ] do
      run = lead!(nurse)
      call = run |> asked_only!() |> set_call!(preconditions: broken)
      assert_refused(run, call, "is not bound to a version")
    end
  end

  test "nobody can send the version a call is for", %{nurse: nurse} do
    refute :preconditions in Ash.Resource.Info.action(Invocation, :request).accept

    assert_raise Ash.Error.Invalid, ~r/No such input `preconditions`/, fn ->
      Invocation
      |> Ash.Changeset.for_create(
        :request,
        %{target: "x.y", invocation_key: "k", preconditions: []},
        actor: nurse,
        tenant: clinic()
      )
      |> Ash.create!()
    end
  end

  describe "where a person confirms each delegation" do
    setup %{nurse: nurse} do
      Agents.ReviewedLead |> Domain.register_agent!() |> Domain.publish_agent_version!(%{})
      ExecutionIdentity.grant_start(nurse.id, "clinic.reviewed_lead")

      run =
        Domain.start_reviewed_run!("clinic.reviewed_lead", "SYNTHETIC: check RN-1", %{},
          actor: nurse,
          tenant: clinic()
        )

      {id, _tool, input} = delegate("d1")
      ScriptedModel.script!([{:tools, [{id, "delegate_reviewed", input}]}])
      {:ok, :waiting} = Stepper.step(ReviewedRun, run.id, opts())
      [call] = calls(run)
      assert call.status == :awaiting_approval
      %{reviewed: run, call: call}
    end

    test "the version is in what they are shown and in what their approval binds", %{
      call: call,
      bound: bound
    } do
      assert [%{"preconditions" => [shown]} = details] = call.authorization_details
      assert shown["id"] == bound.id
      assert shown["agent"] == @helper
      assert shown["version"] == 1
      assert call.approval_digest == Digest.sha256_hex([details])

      # A row that says another version than the one approved is not approved.
      other = Map.put(shown, "id", Ash.UUID.generate())
      set_call!(call, preconditions: [other])

      {:ok, decided} =
        act(call, :apply_decision, %{outcome: :approved, decided_by_id: Ash.UUID.generate()})

      assert {decided.status, decided.error_code} == {:stale, "approval_changed"}
    end

    test "what they approved is what runs", %{reviewed: run, call: call, bound: bound} do
      assert {:ok, :dispatched} = call |> approve!() |> execute()
      assert child(run).agent_version_id == bound.id
    end

    test "approved, and another published before it runs: refused", %{
      reviewed: run,
      call: call,
      bound: bound
    } do
      approved = approve!(call)
      publish_another!(bound)
      assert_refused(run, approved, "is no longer the published one")
    end

    test "published while they were deciding: their approval starts nothing", %{
      reviewed: run,
      call: call,
      bound: bound
    } do
      publish_another!(bound)
      assert_refused(run, approve!(call), "is no longer the published one")
    end
  end
end
