# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.AcceptTest do
  @moduledoc """
  A person's acceptance of a run that completed (`accept`): who may record it, what it holds,
  that it is recorded once, and that nothing else moves with it.
  """

  # Serial: the scripted model is one named process, and the done-condition is read from the
  # application environment.
  use AshAgent.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias AshAgent.Mission.{Approval, NotAPerson}
  alias AshAgent.Run.Stepper
  alias AshAgent.Test.{Agents.CheckReader, Domain, ExecutionIdentity, Run, ScriptedModel}

  @agent "clinic.check_reader"
  @digest "sha256:" <> String.duplicate("a", 64)
  @other "sha256:" <> String.duplicate("b", 64)

  setup do
    on_exit(fn ->
      ExecutionIdentity.restore()
      Application.delete_env(:ash_agent, :test_done_condition)
    end)

    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}
    ExecutionIdentity.grant_start(nurse.id, @agent)
    version = CheckReader |> Domain.register_agent!() |> Domain.publish_agent_version!(%{})
    ScriptedModel.script!([{:text, ~s({"missing": 0})}])
    %{nurse: nurse, version: version}
  end

  defp step(run), do: Stepper.step(Run, run.id, actor: %{id: "machinery"})
  defp reload(run), do: Domain.get_run!(run.id)

  defp start!(nurse, attrs \\ %{}),
    do: Domain.start_run!(@agent, "SYNTHETIC", attrs, actor: nurse)

  defp completed!(nurse, attrs \\ %{}) do
    run = start!(nurse, attrs)
    assert {:ok, :completed} = step(run)
    reload(run)
  end

  defp mission!(version, nurse, criterion) do
    mission =
      Domain.define_mission!(
        %{
          goal_item: "SYNTHETIC-ITEM-1",
          criteria: [
            Map.merge(%{"id" => "AC-1", "version" => 1, "wording" => "SYNTHETIC"}, criterion)
          ],
          criteria_lock: "lock-1",
          agent_key: @agent,
          agent_version_id: version.id
        },
        actor: %{id: "author"}
      )

    Domain.approve_mission!(mission, Approval.digest(mission), actor: nurse)
  end

  defp set!(run, values) do
    {1, _} =
      Repo.update_all(from(r in "agent_runs", where: r.id == type(^run.id, Ecto.UUID)),
        set: values
      )

    reload(run)
  end

  defp steps(run), do: Domain.list_steps!(query: [filter: [run_id: run.id]])

  defp unaccepted?(run),
    do: match?(%{accepted_digest: nil, accepted_by: nil, accepted_at: nil}, reload(run))

  # The run's row without the acceptance, and without what a host stamps on every write.
  defp rest(run) do
    Map.drop(Map.from_struct(run), [
      :__meta__,
      :__metadata__,
      :accepted_digest,
      :accepted_by,
      :accepted_at,
      :revision
    ])
  end

  test "records the person, the digest they accepted and when, and moves nothing else", %{
    nurse: nurse
  } do
    run = completed!(nurse)
    journal = steps(run)
    requests = length(ScriptedModel.requests())
    ref = :telemetry_test.attach_event_handlers(self(), [AshAgent.Mission.Verdict.event()])

    assert {:ok, _} = Domain.accept_run(run, @digest, actor: nurse)
    accepted = reload(run)

    assert %{accepted_digest: @digest, accepted_at: %DateTime{}} = accepted
    assert %{"type" => "person", "id" => id} = accepted.accepted_by
    assert id == nurse.id

    assert rest(accepted) == rest(run)
    assert accepted.status == :completed
    assert steps(run) == journal
    assert {:ok, :skipped} = step(run)
    assert length(ScriptedModel.requests()) == requests
    refute_received {[:ash_agent, :mission, :verdict], ^ref, _, _}
  end

  test "a run its checks found met is completed and not accepted until a person accepts it", %{
    nurse: nurse,
    version: version
  } do
    observe = %{"observe" => [%{"type" => "answer", "expected" => %{"missing" => 0}}]}
    mission = mission!(version, nurse, observe)
    Application.put_env(:ash_agent, :test_done_condition, [])

    run = completed!(nurse, %{mission_id: mission.id})
    assert %{"verdict" => "met"} = run.verdict
    assert unaccepted?(run)

    # Nor does a verdict that says so itself.
    run = set!(run, verdict: %{"verdict" => "met", "decision" => %{"decision" => "accept"}})
    assert unaccepted?(run)

    assert {:ok, %{accepted_digest: @digest, verdict: verdict}} =
             Domain.accept_run(run, @digest, actor: nurse)

    assert verdict == run.verdict
  end

  test "a run a reviewer completed with decide is accepted the same way, and decide records none",
       %{nurse: nurse, version: version} do
    run = start!(nurse, %{mission_id: mission!(version, nurse, %{}).id})
    assert {:ok, :waiting} = step(run)
    waiting = reload(run)
    assert %{blocked_on: :review} = waiting

    assert {:error, %Ash.Error.Invalid{} = error} =
             Domain.accept_run(waiting, @digest, actor: nurse)

    assert Exception.message(error) =~ "only a completed run is accepted; this one is waiting"
    assert %{status: :waiting, blocked_on: :review} = reload(run)

    decided = Domain.decide_run!(waiting, :accept, actor: nurse)
    assert %{"decision" => %{"decision" => "accept"}} = decided.verdict
    assert unaccepted?(run)

    assert {:ok, %{accepted_digest: @digest}} = Domain.accept_run(decided, @digest, actor: nurse)
  end

  describe "is refused, and nothing is recorded" do
    test "without a digest", %{nurse: nurse} do
      run = completed!(nurse)

      for digest <- [nil, "", "   ", "\n\t"] do
        assert {:error, %Ash.Error.Invalid{} = error} =
                 Domain.accept_run(run, digest, actor: nurse)

        assert Exception.message(error) =~ "digest"
      end

      assert {:error, %Ash.Error.Invalid{}} =
               run |> Ash.Changeset.for_update(:accept, %{}, actor: nurse) |> Ash.update()

      assert {:error, %Ash.Error.Invalid{}} =
               Domain.accept_run(run, String.duplicate("a", 129), actor: nurse)

      assert unaccepted?(run)
    end

    test "from anyone but a person acting as themselves", %{nurse: nurse} do
      run = completed!(nurse)

      for opts <- [
            [actor: %{automation: "SYNTHETIC-bot", for: nurse}],
            [actor: %{automation: "SYNTHETIC-bot", for: nurse, agent: @agent}],
            [actor: nurse, context: %{ash_agent: %{run_id: run.id}}],
            [actor: nurse, context: %{ash_agent: %{invocation_id: Ash.UUID.generate()}}]
          ] do
        assert {:error, %Ash.Error.Forbidden{errors: [%NotAPerson{act: "accept a run"}]}} =
                 Domain.accept_run(run, @digest, opts)
      end

      assert {:error, _no_principal} = Domain.accept_run(run, @digest, actor: nil)
      assert unaccepted?(run)
    end

    test "on a run that has not completed, whatever its verdict says", %{nurse: nurse} do
      run = start!(nurse)

      for status <- ~w(queued running waiting failed cancelled) do
        run = set!(run, status: status, verdict: %{"verdict" => "met"})

        assert {:error, %Ash.Error.Invalid{} = error} =
                 Domain.accept_run(run, @digest, actor: nurse)

        assert Exception.message(error) =~ "this one is #{status}"
        assert unaccepted?(run)
      end
    end

    test "a second time, whatever the digest and whoever asks", %{nurse: nurse} do
      run = completed!(nurse)
      first = Domain.accept_run!(run, @digest, actor: nurse)

      for {digest, actor} <- [{@other, nurse}, {@digest, nurse}, {@other, %{id: "nurse-2"}}] do
        assert {:error, %Ash.Error.Invalid{} = error} =
                 Domain.accept_run(reload(run), digest, actor: actor)

        assert Exception.message(error) =~ "accepted already"
      end

      # From a reading taken before the first, on a host without a lock on every write: only
      # the package's own filter stands.
      stale = %{run | revision: first.revision}

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
               Domain.accept_run(stale, @other, actor: nurse)

      kept = reload(run)
      assert kept.accepted_digest == @digest
      assert kept.accepted_by["id"] == nurse.id
      assert kept.accepted_at == first.accepted_at
    end
  end

  test "a continuation of an accepted run is not accepted, and leaves the acceptance", %{
    nurse: nurse
  } do
    run = completed!(nurse)
    Domain.accept_run!(run, @digest, actor: nurse)
    next = Domain.continue_run!(run.id, "SYNTHETIC: cover expired licences.", actor: nurse)

    assert unaccepted?(next)
    assert %{accepted_digest: @digest} = reload(run)
  end

  test "no other action takes the acceptance as input" do
    fields = [:accepted_digest, :accepted_by, :accepted_at]

    for action <- Ash.Resource.Info.actions(Run), action.type in [:create, :update] do
      assert Enum.filter(fields, &(&1 in action.accept)) == []
    end
  end
end
