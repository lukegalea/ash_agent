# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.MissionTest do
  @moduledoc false
  use AshAgent.DataCase, async: false

  alias AshAgent.Mission.{Approval, Verdict}
  alias AshAgent.Run.Stepper
  alias AshAgent.Test.{Agents.CheckReader, Domain, ExecutionIdentity, ScriptedModel}
  alias AshAgent.Test.Run

  @agent "clinic.check_reader"

  @observed %{
    "id" => "AC-1",
    "version" => 1,
    "wording" => "SYNTHETIC: the answer says nothing is missing.",
    "observe" => [%{"type" => "answer", "expected" => %{"missing" => 0}}]
  }

  @judged %{"id" => "AC-2", "version" => 1, "wording" => "SYNTHETIC: the answer is courteous."}

  setup do
    on_exit(fn ->
      ExecutionIdentity.restore()
      Application.delete_env(:ash_agent, :test_done_condition)
    end)

    ScriptedModel.script!([])
    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}
    ExecutionIdentity.grant_start(nurse.id, @agent)
    %{nurse: nurse}
  end

  defp machinery, do: [actor: %{id: "machinery"}]

  defp published! do
    CheckReader
    |> Domain.register_agent!()
    |> Domain.publish_agent_version!(%{})
  end

  defp mission!(version, attrs \\ %{}) do
    Domain.define_mission!(
      Map.merge(
        %{
          goal_item: "SYNTHETIC-ITEM-1",
          goal_version: 1,
          criteria: [@observed],
          criteria_lock: "lock-1",
          agent_key: @agent,
          agent_version_id: version.id,
          max_tool_calls: 4
        },
        attrs
      ),
      actor: %{id: "author"}
    )
  end

  defp approved!(mission, person),
    do: Domain.approve_mission!(mission, Approval.digest(mission), actor: person)

  defp start!(mission, nurse),
    do:
      Domain.start_run!(@agent, "SYNTHETIC: check RN-1", %{mission_id: mission.id}, actor: nurse)

  # A done-condition's name as the database holds it, whatever its module has become since.
  defp stored!(mission, name), do: Ash.Seed.update!(mission, %{done_condition: name})

  # The module loses the behaviour after its host compiled, until the test ends.
  defp former_done_condition! do
    {module, binary, _path} = :code.get_object_code(AshAgent.Test.FormerDoneCondition)

    on_exit(fn ->
      :code.purge(module)
      {:module, ^module} = :code.load_binary(module, ~c"nofile", binary)
    end)

    AshAgent.Test.FormerDoneCondition.lose_behaviour!()
  end

  defp step(run), do: Stepper.step(Run, run.id, machinery())
  defp reload(run), do: Domain.get_run!(run.id)

  # The step in a process of its own, as a worker takes it: what kills it does not kill the test.
  defp step_apart(run) do
    test = self()
    callers = [test | Process.get(:"$callers", [])]

    {pid, ref} =
      spawn_monitor(fn ->
        Process.put(:"$callers", callers)
        send(test, {:stepped, self(), step(run)})
      end)

    receive do
      {:stepped, ^pid, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, :process, ^pid, reason} ->
        {:died, reason}
    after
      5_000 -> flunk("the step neither answered nor died")
    end
  end

  defp steps(run),
    do: Domain.list_steps!(query: [filter: [run_id: run.id], sort: [seq: :asc]])

  defp text(step), do: Enum.map_join(step.parts, &(&1["text"] || &1[:text] || ""))

  # What a node restart leaves: the run `running` under a lease nobody renews. The recover sweep
  # queues it again once the lease is past.
  defp restart!(run) do
    run |> reload() |> Ash.Seed.update!(%{lease_expires_at: ~U[2026-01-01 00:00:00.000000Z]})
    assert %{status: :queued} = Domain.recover_run!(reload(run), machinery())
  end

  # `count` answers with nothing after them: each one's check ended its step.
  defp answered!(run, count) do
    for seq <- 1..count do
      Ash.Seed.seed!(AshAgent.Test.Step, %{
        run_id: run.id,
        seq: seq,
        role: :assistant,
        parts: [%{"type" => "text", "text" => ~s({"missing": #{seq}})}],
        tool_calls: []
      })
    end

    Ash.Seed.update!(run, %{step_seq: count, step_count: count})
  end

  defp done_condition(settings),
    do: Application.put_env(:ash_agent, :test_done_condition, settings)

  describe "approval" do
    test "a person approves the digest they were shown, and the approval holds", %{nurse: nurse} do
      mission = mission!(published!())
      assert mission.status == :draft
      refute Approval.current?(mission)

      approved = approved!(mission, nurse)

      assert %{status: :approved, approved_by: %{"type" => "person", "id" => id}} = approved
      assert id == nurse.id
      assert approved.approval_digest == Approval.digest(mission)
      assert Approval.current?(approved)
    end

    test "an approval of a digest the mission no longer has is refused", %{nurse: nurse} do
      mission = mission!(published!())

      assert {:error, error} =
               Domain.approve_mission(mission, String.duplicate("0", 64), actor: nurse)

      assert Exception.message(error) =~ "changed since it was shown"
    end

    test "an automation principal cannot approve, even acting for a person", %{nurse: nurse} do
      mission = mission!(published!())
      bot = %{automation: "SYNTHETIC-bot", for: nurse}

      assert {:error, %Ash.Error.Forbidden{errors: [%AshAgent.Mission.NotAPerson{}]}} =
               Domain.approve_mission(mission, Approval.digest(mission), actor: bot)
    end

    test "an approval asked for from inside an agent run is refused", %{nurse: nurse} do
      mission = mission!(published!())

      assert {:error, %Ash.Error.Forbidden{errors: [%AshAgent.Mission.NotAPerson{}]}} =
               mission
               |> Ash.Changeset.for_update(:approve, %{digest: Approval.digest(mission)},
                 actor: nurse,
                 context: %{ash_agent: %{run_id: Ash.UUID.generate()}}
               )
               |> Ash.update()
    end

    test "revising what the approval bound returns the mission to draft; other revisions keep it",
         %{nurse: nurse} do
      approved = approved!(mission!(published!()), nurse)

      kept = Domain.revise_mission!(approved, %{max_tool_calls: 4}, actor: nurse)
      assert Approval.current?(kept)

      revised = Domain.revise_mission!(kept, %{max_tool_calls: 9}, actor: nurse)
      assert %{status: :draft, approval_digest: nil, approved_by: nil} = revised
      refute Approval.current?(revised)
    end

    test "changing the goal, the criteria lock or any meter of the envelope after approval invalidates it",
         %{nurse: nurse} do
      version = published!()

      approved =
        mission!(version, %{
          max_prompt_tokens: 1_000,
          max_output_tokens: 100,
          max_tool_calls: 4,
          deadline: 600
        })
        |> approved!(nurse)

      changes = [
        goal_item: %{goal_item: "SYNTHETIC-ITEM-2"},
        goal_version: %{goal_version: 2},
        criteria: %{criteria: [Map.put(@observed, "version", 2)]},
        criteria_lock: %{criteria_lock: "lock-2"},
        max_prompt_tokens: %{max_prompt_tokens: 2_000},
        max_output_tokens: %{max_output_tokens: 200},
        max_tool_calls: %{max_tool_calls: 5},
        deadline: %{deadline: 1_200}
      ]

      # The control: the mission as approved starts a run.
      assert start!(approved, nurse).mission_id == approved.id

      Enum.reduce(changes, approved, fn {field, change}, approved ->
        revised = Domain.revise_mission!(approved, change, actor: nurse)

        assert %{status: :draft, approval_digest: nil, approved_by: nil} = revised,
               "still approved after #{field} changed"

        refute Approval.current?(revised)

        assert {:error, error} =
                 Domain.start_run(@agent, "SYNTHETIC", %{mission_id: revised.id}, actor: nurse)

        assert Exception.message(error) =~ "not approved"

        # Approved again, as revised, for the next change.
        approved!(revised, nurse)
      end)
    end

    test "the approval binds the write scope and the agent version", %{nurse: nurse} do
      version = published!()

      approved =
        approved!(
          mission!(version, %{write_scope: %{"actions" => ["Clinic.Check.record"]}}),
          nurse
        )

      assert Approval.current?(approved)

      assert %{
               "write_scope" => %{"actions" => ["Clinic.Check.record"]},
               "agent" => %{"key" => @agent, "version_id" => version_id}
             } = Approval.bound(approved)

      assert version_id == version.id

      # The fragment has no action that changes these; this stands in for a host action
      # that would, after which the approval must no longer hold.
      for changes <- [
            %{write_scope: %{"actions" => ["Clinic.Check.record", "Clinic.Check.read"]}},
            %{agent_version_id: Ash.UUID.generate()},
            %{agent_key: "clinic.other_agent"}
          ] do
        changed = struct(approved, changes)

        refute Approval.current?(changed), "still current after #{inspect(Map.keys(changes))}"
      end
    end

    test "the digest is what it was for a mission that names no done-condition" do
      mission =
        struct(AshAgent.Test.Mission,
          goal_item: "SYNTHETIC-ITEM-1",
          goal_version: 1,
          criteria: [%{"id" => "AC-1"}],
          criteria_lock: "lock-1",
          max_tool_calls: 4,
          agent_key: @agent,
          agent_version_id: "8b0c5d4e-0000-4000-8000-000000000001"
        )

      # As computed before the field existed.
      assert Approval.digest(mission) ==
               "20624a163839eb495d2aedfeb6111ad522ff3b1ea44256257dc1565b6972a72e"

      refute Map.has_key?(Approval.bound(mission), "done_condition")

      named = %{mission | done_condition: "Elixir.AshAgent.Test.MissionDoneCondition"}

      assert Approval.digest(named) ==
               "adcce00999ff1e068e579350e72cb9d01aeeceab8350cc5f730b619339757bb9"
    end

    test "the approval binds the done-condition a mission names", %{nurse: nurse} do
      name = "Elixir.AshAgent.Test.MissionDoneCondition"
      mission = mission!(published!(), %{done_condition: AshAgent.Test.MissionDoneCondition})
      assert %{"done_condition" => ^name} = Approval.bound(mission)

      # The digest of the same mission without the name: what a screen that left it out shows.
      without = Approval.digest(%{mission | done_condition: nil})
      assert {:error, error} = Domain.approve_mission(mission, without, actor: nurse)
      assert Exception.message(error) =~ "changed since it was shown"

      approved = approved!(mission, nurse)
      assert Approval.current?(approved)
      refute Approval.current?(%{approved | done_condition: nil})
    end

    test "a done-condition changed after the approval stops the run before its next model call",
         %{nurse: nurse} do
      version = published!()
      named = %{done_condition: AshAgent.Test.MissionDoneCondition}

      # No action changes it: this is a write from outside.
      for {attrs, later} <- [
            {%{}, "Elixir.AshAgent.Test.MissionDoneCondition"},
            {named, nil},
            {named, "Elixir.AshAgent.Test.FormerDoneCondition"}
          ] do
        ScriptedModel.script!([{:text, ~s({"missing": 0})}])
        mission = version |> mission!(attrs) |> approved!(nurse)
        run = start!(mission, nurse)
        stored!(mission, later)

        step(run)

        assert %{
                 status: :failed,
                 failure_class: :denied,
                 error_code: "mission_not_approved",
                 step_count: 0
               } = reload(run)
      end
    end

    test "a mission without a goal is not a mission", %{nurse: _nurse} do
      assert {:error, error} =
               Domain.define_mission(
                 %{
                   goal_item: "SYNTHETIC-ITEM-1",
                   criteria: [],
                   criteria_lock: "lock-1",
                   agent_key: @agent,
                   agent_version_id: Ash.UUID.generate()
                 },
                 actor: %{id: "author"}
               )

      assert Exception.message(error) =~ "a mission without a goal is not a mission"
    end
  end

  describe "a run under a mission" do
    test "binds the approved mission: its lock, its envelope, its version and the earlier deadline",
         %{nurse: nurse} do
      version = published!()
      mission = mission!(version, %{deadline: 60, max_output_tokens: 100}) |> approved!(nurse)

      # A later version does not move the mission's runs.
      AshAgent.Test.Agents.CheckReaderCandidate
      |> Domain.register_agent!()
      |> Domain.publish_agent_version!()

      run = start!(mission, nurse)

      assert run.mission_id == mission.id
      assert run.criteria_lock == "lock-1"
      assert run.agent_version_id == version.id
      assert run.envelope == %{"tool_calls" => 4, "output_tokens" => 100}
      assert DateTime.diff(run.deadline_at, DateTime.utc_now()) in 50..60
    end

    test "a mission that is not approved, or is for another agent, starts no run", %{nurse: nurse} do
      version = published!()
      draft = mission!(version)

      assert {:error, error} =
               Domain.start_run(@agent, "SYNTHETIC", %{mission_id: draft.id}, actor: nurse)

      assert Exception.message(error) =~ "not approved"

      other = mission!(version, %{agent_key: "clinic.other"}) |> approved!(nurse)

      assert {:error, error} =
               Domain.start_run(@agent, "SYNTHETIC", %{mission_id: other.id}, actor: nurse)

      assert Exception.message(error) =~ "is for clinic.other"
    end

    test "is done when its criteria are met, and records the verdict", %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      run = published!() |> mission!() |> approved!(nurse) |> start!(nurse)

      assert {:ok, :completed} = step(run)

      run = reload(run)
      assert run.output == %{"value" => %{"missing" => 0}}

      assert %{
               "verdict" => "met",
               "criteria_lock" => "lock-1",
               "criteria" => [%{"id" => "AC-1", "verdict" => "met", "stage" => "observed"}]
             } = run.verdict
    end

    test "an answer that casts but does not meet a criterion gets a repair turn naming it",
         %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 3})}, {:text, ~s({"missing": 0})}])
      run = published!() |> mission!() |> approved!(nurse) |> start!(nurse)

      assert {:ok, :queued} = step(run)

      queued = reload(run)
      assert %{repair_count: 1, verdict: %{"verdict" => "not_met"}, output: nil} = queued
      assert text(List.last(steps(run))) =~ "AC-1: the answer does not hold it"

      assert {:ok, :completed} = step(run)
      assert %{verdict: %{"verdict" => "met"}} = reload(run)
    end

    test "past max_repairs, a run whose criteria are not met fails as rejected", %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 3})}, {:text, ~s({"missing": 2})}])
      run = published!() |> mission!() |> approved!(nurse) |> start!(nurse)

      assert {:ok, :queued} = step(run)
      assert {:ok, :failed} = step(run)

      assert %{
               failure_class: :rejected,
               error_code: "criteria_not_met",
               verdict: %{"verdict" => "not_met"}
             } = reload(run)
    end

    test "a judged criterion with no judge sends the run to a person, who decides",
         %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])

      run =
        published!()
        |> mission!(%{criteria: [@observed, @judged]})
        |> approved!(nurse)
        |> start!(nurse)

      assert {:ok, :waiting} = step(run)

      waiting = reload(run)
      assert %{status: :waiting, blocked_on: :review} = waiting
      assert waiting.output == %{"value" => %{"missing" => 0}}

      assert %{"verdict" => "insufficient", "criteria" => [_, %{"stage" => "judged"}]} =
               waiting.verdict

      refute Ash.load!(waiting, :needs_step).needs_step
      assert {:ok, :skipped} = step(run)

      decided = Domain.decide_run!(waiting, :accept, %{note: "SYNTHETIC: fine"}, actor: nurse)
      assert decided.status == :completed
      assert decided.verdict["decision"]["decision"] == "accept"
    end

    test "a judge's review goes to a person even when every other criterion is met, never to the result",
         %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}, {:text, ~s({"missing": 0})}])

      judge = fn verdict ->
        fn criterion, _run, _mission, _opts ->
          %{"id" => criterion["id"], "verdict" => verdict, "reasons" => ["SYNTHETIC"]}
        end
      end

      version = published!()

      start = fn ->
        version
        |> mission!(%{criteria: [@observed, @judged]})
        |> approved!(nurse)
        |> start!(nurse)
      end

      done_condition(judge: judge.("review"))
      run = start.()
      assert {:ok, :waiting} = step(run)
      waiting = reload(run)
      assert %{status: :waiting, blocked_on: :review, verdict: %{"verdict" => "review"}} = waiting
      refute waiting.status == :completed

      # The control: the same run with the judge's criterion met completes.
      done_condition(judge: judge.("met"))
      run = start.()
      assert {:ok, :completed} = step(run)
      assert %{verdict: %{"verdict" => "met"}} = reload(run)
    end

    test "a judged criterion's entry keeps the judge's cited atoms and its results",
         %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}, {:text, ~s({"missing": 0})}])

      judge = fn criterion, _run, _mission, _opts ->
        %{
          "id" => criterion["id"],
          "verdict" => "met",
          "reasons" => ["SYNTHETIC"],
          "cited" => ["A000000000000"],
          "judged" => [%{"verdict" => "supports", "cited" => ["A000000000000"]}]
        }
      end

      done_condition(judge: judge)

      run =
        published!()
        |> mission!(%{criteria: [@judged]})
        |> approved!(nurse)
        |> start!(nurse)

      assert {:ok, :completed} = step(run)

      assert %{verdict: %{"criteria" => [entry]}} = reload(run)
      assert entry["cited"] == ["A000000000000"]
      assert entry["judged"] == [%{"verdict" => "supports", "cited" => ["A000000000000"]}]
      refute Map.has_key?(entry, "ledger")
      refute Map.has_key?(entry, "cut")
    end

    # A run judged with `result` merged into the judge's entry: the step's result, and the run.
    defp judged(nurse, result, version \\ nil) do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}, {:text, ~s({"missing": 0})}])

      done_condition(
        judge: fn criterion, _run, _mission, _opts ->
          Map.merge(%{"id" => criterion["id"], "verdict" => "met", "reasons" => []}, result)
        end
      )

      run =
        (version || published!())
        |> mission!(%{criteria: [@judged]})
        |> approved!(nurse)
        |> start!(nurse)

      {step(run), reload(run)}
    end

    test "a NUL or bytes that are not text in a not_met reason leave the run its repair turn",
         %{nurse: nurse} do
      reason = "SYNTHETIC a" <> <<0>> <> "b" <> <<0xFF>> <> "c"

      assert {{:ok, :queued}, run} =
               judged(nurse, %{"verdict" => "not_met", "reasons" => [reason]})

      assert %{status: :queued, repair_count: 1, verdict: %{"verdict" => "not_met"}} = run
      assert text(List.last(steps(run))) =~ "SYNTHETIC a\\u0000b\uFFFDc"
    end

    test "a NUL in the self-check prompt does not fail the run", %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      done_condition(self_check_prompt: "SYNTHETIC check" <> <<0>> <> "it")
      run = published!() |> mission!() |> approved!(nurse) |> start!(nurse)

      assert {:ok, :queued} = step(run)
      assert text(List.last(steps(run))) == "SYNTHETIC check\\u0000it"
    end

    test "what a judge returns as its account is stored whatever its terms", %{nurse: nurse} do
      assert {{:ok, :completed}, %{verdict: %{"criteria" => [entry]}}} =
               judged(nurse, %{
                 "cited" => ["A1", <<0xFF>>],
                 "judged" => [%{answer: {:supports, 0.9}, at: ~U[2026-01-01 00:00:00Z]}],
                 "ledger" => {:row, 7}
               })

      assert entry["cited"] == ["A1", "\uFFFD"]

      assert entry["judged"] == [
               %{"answer" => "{:supports, 0.9}", "at" => "2026-01-01T00:00:00Z"}
             ]

      assert entry["ledger"] == "{:row, 7}"
      refute Map.has_key?(entry, "cut")
    end

    test "a reason or a key that is no text leaves a not_met its repair turn", %{nurse: nurse} do
      version = published!()

      for {reasons, shown} <- [
            {[{:missing, 3}, ~D[2026-01-01], :late, %{a: 1}],
             ["{:missing, 3}", "2026-01-01", "late", "%{a: 1}"]},
            {{:missing, 3}, ["{:missing, 3}"]},
            {["a" | {:b}], [~s(["a" | {:b}])]},
            {"plain", ["plain"]}
          ] do
        result = %{"verdict" => "not_met", "reasons" => reasons, {:a, "key"} => {1, 2}}
        assert {{:ok, :queued}, run} = judged(nurse, result, version)
        assert %{"verdict" => "not_met", "criteria" => [entry]} = run.verdict
        assert entry["reasons"] == shown
        assert text(List.last(steps(run))) =~ Enum.join(shown, "; ")
      end
    end

    test "a host's own check is read whatever its keys and reasons are", %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])

      done_condition(
        check: fn ->
          entries = [%{"id" => {:ac, 1}, "verdict" => "not_met", "reasons" => [%{a: {1}}]}, :odd]
          {:ok, %{{:a, 1} => 1, verdict: "not_met", criteria: entries}}
        end
      )

      run = published!() |> mission!() |> approved!(nurse) |> start!(nurse)
      assert {:ok, :queued} = step(run)
      assert %{"verdict" => "not_met", "{:a, 1}" => 1} = reload(run).verdict
      assert text(List.last(steps(run))) =~ ~s(- {:ac, 1}: %{"a" => "{1}"})
    end

    test "what raised is named by its type: its message may quote what it was reading",
         %{nurse: nurse} do
      version = published!()
      boom = fn -> raise "SYNTHETIC-OUTPUT " <> String.duplicate("x", 100_000) end
      wrong = fn -> %{output: "SYNTHETIC-OUTPUT"} end

      for {settings, reason} <- [
            {[judge: fn _, _, _, _ -> boom.() end], "the check of AC-2 raised: RuntimeError"},
            {[judge: fn _, _, _, _ -> {:ok, {:odd, wrong.()}} end],
             "the check returned no verdict entry"},
            {[evidence: fn _ -> boom.() end], "no evidence: evidence/4 raised RuntimeError"},
            {[evidence: fn _ -> wrong.() end],
             "no evidence: evidence/4 returned neither {:ok, evidence} nor {:error, reason}"},
            {[journeys: fn _, _, _ -> boom.() end],
             "the journeys could not be run: RuntimeError"},
            {[check: boom], "the done-condition raised: RuntimeError"},
            {[check: wrong], "the done-condition gave no verdict"}
          ] do
        done_condition(settings)
        ScriptedModel.script!([{:text, ~s({"missing": 0})}])
        criteria = if settings[:judge], do: [@judged], else: [@observed]
        run = version |> mission!(%{criteria: criteria}) |> approved!(nurse) |> start!(nurse)

        assert {:ok, :waiting} = step(run)
        verdict = reload(run).verdict
        assert verdict["verdict"] == "insufficient"

        assert reason in Enum.flat_map([verdict | verdict["criteria"]], &(&1["reasons"] || []))
        refute inspect(verdict, limit: :infinity) =~ "SYNTHETIC-OUTPUT"
      end
    end

    test "a value the database would refuse, or that repeats itself, is left out",
         %{nurse: nurse} do
      deep = Enum.reduce(1..20_000, "x", fn _level, term -> [term] end)
      number = Integer.pow(10, 140_000)
      version = published!()

      # Built where it is returned: a copy between processes would write it out in full.
      shared = fn -> Enum.reduce(1..40, "x", fn _level, term -> [term, term] end) end

      for make <- [fn -> deep end, fn -> number end, shared] do
        done_condition(
          judge: fn _criterion, _run, _mission, _opts ->
            term = make.()
            account = %{"cited" => ["A1", term, "A2"], "judged" => term, "ledger" => %{row: term}}
            Map.merge(account, %{"verdict" => "met", "reasons" => []})
          end
        )

        ScriptedModel.script!([{:text, ~s({"missing": 0})}])
        run = version |> mission!(%{criteria: [@judged]}) |> approved!(nurse) |> start!(nurse)
        assert {:ok, :completed} = step(run)
        run = reload(run)
        assert %{"verdict" => "met", "criteria" => [entry]} = run.verdict
        assert entry["cited"] == ["A1"]
        assert entry["cut"]["cited"] == %{"kept" => 1, "of" => 3}
        assert %{"kept" => 0} = entry["cut"]["judged"]
        assert entry["cut"]["ledger"] == %{"kept" => 0, "of" => 1}

        # Outside the three fields: a journey's entry and a host's own check.
        ScriptedModel.script!([{:text, ~s({"missing": 0})}, {:text, ~s({"missing": 0})}])

        done_condition(
          journeys: fn _run, _mission, _observed ->
            {:ok, [%{id: "J-1", verdict: "met", note: make.()}]}
          end
        )

        run = version |> mission!() |> approved!(nurse) |> start!(nurse)
        assert {:ok, :completed} = step(run)
        assert inspect(reload(run).verdict, limit: :infinity) =~ "(left out: "

        done_condition(check: fn -> {:ok, %{"verdict" => "met", "note" => make.()}} end)
        run = version |> mission!() |> approved!(nurse) |> start!(nurse)
        assert {:ok, :completed} = step(run)
        assert inspect(reload(run).verdict, limit: :infinity) =~ "(left out: "
      end
    end

    test "a list of 32,768 bytes of JSON is kept whole, and one byte more is cut",
         %{nurse: nurse} do
      version = published!()

      # ["a…","b","c"]: 2 brackets, 2 commas and 6 quotation marks round 32,758 letters.
      fits = [String.duplicate("a", 32_756), "b", "c"]
      over = [String.duplicate("a", 32_757), "b", "c"]
      assert byte_size(Jason.encode!(fits)) == 32_768

      # One text: two quotation marks.
      text = String.duplicate("a", 32_766)

      {_, %{verdict: %{"criteria" => [entry]}}} =
        judged(nurse, %{"cited" => fits, "judged" => over, "ledger" => text}, version)

      assert entry["cited"] == fits
      assert entry["judged"] == Enum.take(over, 2)
      assert entry["ledger"] == text
      assert entry["cut"] == %{"judged" => %{"kept" => 2, "of" => 3}}

      {_, %{verdict: %{"criteria" => [entry]}}} =
        judged(nurse, %{"ledger" => text <> "a"}, version)

      assert entry["cut"] == %{"ledger" => %{"kept" => 0, "of" => 1}}
    end

    test "an empty cited is kept: the judge cited nothing", %{nurse: nurse} do
      version = published!()
      assert {_, %{verdict: %{"criteria" => [entry]}}} = judged(nurse, %{"cited" => []}, version)
      assert entry["cited"] == []

      assert {_, %{verdict: %{"criteria" => [entry]}}} = judged(nurse, %{"cited" => nil}, version)
      refute Map.has_key?(entry, "cited")
    end

    test "a judge's account past the bound is cut to whole items, and the entry says so",
         %{nurse: nurse} do
      # 100 items of 1,000 bytes and more, one value that does not fit at all.
      results = for n <- 1..100, do: %{"n" => n, "text" => String.duplicate("x", 1_000)}
      account = %{"cited" => [String.duplicate("A", 40_000)], "judged" => results}

      version = published!()

      for verdict <- ["met", "not_met", "review", "insufficient", "no such verdict"] do
        {_, %{verdict: recorded}} =
          judged(
            nurse,
            Map.merge(account, %{"verdict" => verdict, "ledger" => "row-7"}),
            version
          )

        [entry] = recorded["criteria"]
        assert entry["verdict"] == Verdict.normal(verdict)
        assert recorded["verdict"] == Verdict.normal(verdict)

        kept = length(entry["judged"])
        assert kept in 1..99
        assert entry["judged"] == Enum.take(results, kept)
        assert byte_size(Jason.encode!(entry["judged"])) <= 32_768

        # Absent, not empty: an empty list would say that the judge cited nothing.
        refute Map.has_key?(entry, "cited")

        assert entry["cut"] == %{
                 "cited" => %{"kept" => 0, "of" => 1},
                 "judged" => %{"kept" => kept, "of" => 100}
               }

        assert entry["ledger"] == "row-7"
      end
    end

    test "a journey's entry is bounded as a judge's is", %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])

      done_condition(
        journeys: fn _run, _mission, _observed ->
          {:ok,
           [
             %{
               id: "J-1",
               verdict: "met",
               note: "SYNTHETIC",
               judged: String.duplicate("x", 40_000)
             }
           ]}
        end
      )

      run = published!() |> mission!() |> approved!(nurse) |> start!(nurse)
      assert {:ok, :completed} = step(run)

      assert %{verdict: %{"criteria" => [_observed, entry]}} = reload(run)

      assert entry == %{
               "id" => "J-1",
               "stage" => "journeys",
               "verdict" => "met",
               "note" => "SYNTHETIC",
               "cut" => %{"judged" => %{"kept" => 0, "of" => 1}}
             }
    end

    test "a person may send a run under review back with a repair turn, or reject it",
         %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}, {:text, ~s({"missing": 0})}])

      run =
        published!()
        |> mission!(%{criteria: [@judged]})
        |> approved!(nurse)
        |> start!(nurse)

      assert {:ok, :waiting} = step(run)

      repaired =
        Domain.decide_run!(reload(run), :repair, %{note: "SYNTHETIC: say more"}, actor: nurse)

      assert %{status: :queued, repair_count: 1, output: nil} = repaired
      assert text(List.last(steps(run))) == "SYNTHETIC: say more"

      assert {:ok, :waiting} = step(run)

      rejected = Domain.decide_run!(reload(run), :reject, actor: nurse)

      assert %{status: :failed, failure_class: :rejected, error_code: "verdict_rejected"} =
               rejected
    end

    test "the host's self-check turn comes once, before the done-condition", %{nurse: nurse} do
      done_condition(self_check_prompt: "SYNTHETIC: check your work against each criterion.")
      ScriptedModel.script!([{:text, ~s({"missing": 3})}, {:text, ~s({"missing": 0})}])
      run = published!() |> mission!() |> approved!(nurse) |> start!(nurse)

      assert {:ok, :queued} = step(run)
      checked = reload(run)
      assert %{self_checked?: true, repair_count: 0, verdict: nil} = checked
      assert text(List.last(steps(run))) =~ "check your work"

      assert {:ok, :completed} = step(run)
    end

    test "a mission's own done-condition decides its runs, not the run resource's", %{
      nurse: nurse
    } do
      done_condition(self_check_prompt: "SYNTHETIC: the run's own self check.")
      ScriptedModel.script!([{:text, ~s({"missing": 0})}, {:text, ~s({"missing": 0})}])

      mission = mission!(published!(), %{done_condition: AshAgent.Test.MissionDoneCondition})
      assert mission.done_condition == "Elixir.AshAgent.Test.MissionDoneCondition"

      run = mission |> approved!(nurse) |> start!(nurse)

      assert {:ok, :queued} = step(run)
      assert text(List.last(steps(run))) =~ "the mission's own self check"
      assert {:ok, :completed} = step(run)

      assert reload(run).verdict["done_condition"] ==
               %{"name" => "AshAgent.Test.MissionDoneCondition", "from" => "mission"}
    end

    test "a mission that names no done-condition falls back to the run resource's", %{
      nurse: nurse
    } do
      done_condition(self_check_prompt: "SYNTHETIC: the run's own self check.")
      ScriptedModel.script!([{:text, ~s({"missing": 0})}, {:text, ~s({"missing": 0})}])
      run = published!() |> mission!() |> approved!(nurse) |> start!(nurse)

      assert {:ok, :queued} = step(run)
      assert text(List.last(steps(run))) =~ "the run's own self check"
      assert {:ok, :completed} = step(run)

      assert reload(run).verdict["done_condition"] ==
               %{"name" => "AshAgent.Test.DoneCondition", "from" => "run"}
    end

    test "a blank done-condition is refused, and does not read as none" do
      version = published!()

      for blank <- ["", "  ", "\n\t", "Elixir."] do
        error =
          assert_raise Ash.Error.Invalid, fn -> mission!(version, %{done_condition: blank}) end

        assert Exception.message(error) =~ "is blank"
      end

      assert %{done_condition: nil} = mission!(version, %{done_condition: nil})
      assert %{done_condition: nil} = mission!(version)
    end

    test "a mission may name only a done-condition the host lists, as a module or as text" do
      version = published!()
      former_done_condition!()

      for name <- [
            AshAgent.Test.MissionDoneCondition,
            "Elixir.AshAgent.Test.MissionDoneCondition",
            "AshAgent.Test.MissionDoneCondition"
          ] do
        assert mission!(version, %{done_condition: name}).status == :draft
      end

      unknown = "SYNTHETIC.Unknown#{System.unique_integer([:positive])}"

      for {name, message} <- [
            # Implements the behaviour, and is not listed.
            {AshAgent.Test.DoneCondition, "is not one of the done-conditions"},
            {String, "is not one of the done-conditions"},
            {unknown, "#{unknown} is not one of the done-conditions"},
            {AshAgent.Test.FormerDoneCondition,
             "does not implement AshAgent.Mission.DoneCondition"}
          ] do
        error =
          assert_raise Ash.Error.Invalid, fn -> mission!(version, %{done_condition: name}) end

        assert Exception.message(error) =~ message
      end

      # No atom was made of it.
      assert_raise ArgumentError, fn -> String.to_existing_atom("Elixir." <> unknown) end
    end

    test "a host that lists no done-conditions lets no mission name one" do
      assert {:error, message} =
               AshAgent.Mission.NamedCondition.resolve(
                 AshAgent.Test.Run,
                 "AshAgent.Test.MissionDoneCondition"
               )

      assert message =~ "is not one of the done-conditions the host lists"
    end

    test "a stored name that stands for no done-condition still loads, lists and retires, and a person decides",
         %{nurse: nurse} do
      version = published!()
      unknown = "Elixir.SYNTHETIC.Gone#{System.unique_integer([:positive])}"
      former_done_condition!()

      for {name, why} <- [
            {"", "is blank"},
            {unknown, "is not one of the done-conditions the host lists"},
            {"Elixir.AshAgent.Test.FormerDoneCondition",
             "does not implement AshAgent.Mission.DoneCondition"}
          ] do
        draft = version |> mission!() |> stored!(name)

        # Approved while its module was there.
        approved =
          Ash.Seed.update!(draft, %{
            status: :approved,
            approval_digest: Approval.digest(draft),
            approved_by: %{"type" => "person", "id" => nurse.id}
          })

        assert Approval.current?(Domain.get_mission!(approved.id))
        ScriptedModel.script!([{:text, ~s({"missing": 0})}])
        run = start!(approved, nurse)

        assert {:ok, :waiting} = step(run)

        assert %{status: :waiting, blocked_on: :review, output: %{}, verdict: verdict} =
                 reload(run)

        assert %{"verdict" => "insufficient", "reasons" => [reason]} = verdict
        assert reason =~ why

        assert verdict["done_condition"] ==
                 %{"name" => String.replace_prefix(name, "Elixir.", ""), "from" => "mission"}

        assert %{status: :completed} = Domain.decide_run!(reload(run), :accept, actor: nurse)

        # A mission that could not run can still be read and ended, and not approved.
        assert %{done_condition: ^name} = Ash.get!(AshAgent.Test.Mission, approved.id)
        assert approved.id in Enum.map(Ash.read!(AshAgent.Test.Mission), & &1.id)
        revised = Domain.revise_mission!(approved, %{goal_version: 2}, actor: nurse)

        assert {:error, error} =
                 Domain.approve_mission(revised, Approval.digest(revised), actor: nurse)

        assert Exception.message(error) =~ why
        assert %{status: :retired, done_condition: ^name} = Domain.retire_mission!(revised)
      end

      assert_raise ArgumentError, fn -> String.to_existing_atom(unknown) end
    end

    test "a done-condition that raises, exits or throws in any callback leaves a person to decide",
         %{nurse: nurse} do
      version = published!()

      for {how, words} <- [
            {fn -> exit({:timeout, "SYNTHETIC-OUTPUT"}) end, "the done-condition exited"},
            {fn -> throw({:odd, "SYNTHETIC-OUTPUT"}) end, "the done-condition threw a value"},
            {fn -> raise "SYNTHETIC-OUTPUT" end, "the done-condition raised: RuntimeError"}
          ],
          settings <- [
            [check: how],
            [self_check_prompt: how],
            [lease_for: fn _run, _mission -> how.() end]
          ] do
        done_condition(settings)
        ScriptedModel.script!([{:text, ~s({"missing": 0})}])
        run = version |> mission!(%{criteria: [@judged]}) |> approved!(nurse) |> start!(nurse)

        assert {:ok, :waiting} = step(run)
        assert %{status: :waiting, blocked_on: :review, verdict: verdict} = reload(run)
        assert %{"verdict" => "insufficient", "reasons" => [reason]} = verdict
        assert reason =~ words
        refute inspect(verdict) =~ "SYNTHETIC-OUTPUT"
      end
    end

    test "a judge that does not return costs its own criterion and no other", %{nurse: nurse} do
      version = published!()
      other = %{@judged | "id" => "AC-3"}

      # A process that never answers: a judge's call to it times out, as a slow model's does.
      silent = spawn_link(fn -> Process.sleep(:infinity) end)
      timeout = fn -> GenServer.call(silent, "SYNTHETIC-OUTPUT", 10) end
      raised = {%RuntimeError{message: "SYNTHETIC-OUTPUT"}, []}

      for {how, reason} <- [
            {fn -> exit({raised, {GenServer, :call, ["SYNTHETIC-OUTPUT"]}}) end,
             "the check of AC-2 exited: RuntimeError"},
            {fn -> exit("SYNTHETIC-OUTPUT") end, "the check of AC-2 exited"},
            # Looks like an exception, and is none.
            {fn -> exit(%{__exception__: true, message: "SYNTHETIC-OUTPUT"}) end,
             "the check of AC-2 exited"},
            {fn -> exit(:SYNTHETIC_OUTPUT) end, "the check of AC-2 exited"},
            {fn -> throw("SYNTHETIC-OUTPUT") end, "the check of AC-2 threw a value"},
            {fn -> raise "SYNTHETIC-OUTPUT" end, "the check of AC-2 raised: RuntimeError"},
            {timeout, "the check of AC-2 exited: timeout"}
          ],
          {verdict, outcome, folded} <- [
            {"met", :waiting, "insufficient"},
            {"not_met", :queued, "not_met"}
          ] do
        done_condition(
          judge: fn
            %{"id" => "AC-2"}, _, _, _ -> how.()
            _other, _, _, _ -> %{"verdict" => verdict, "reasons" => ["SYNTHETIC: because."]}
          end
        )

        ScriptedModel.script!([{:text, ~s({"missing": 0})}])
        mission = mission!(version, %{criteria: [@judged, other]})
        run = mission |> approved!(nurse) |> start!(nurse)

        assert {:ok, ^outcome} = step(run)
        run = reload(run)
        assert %{"verdict" => ^folded, "criteria" => [failed, kept]} = run.verdict

        assert %{"id" => "AC-2", "verdict" => "insufficient", "reasons" => [^reason]} = failed

        assert %{"id" => "AC-3", "verdict" => ^verdict, "reasons" => ["SYNTHETIC: because."]} =
                 kept

        refute inspect(run.verdict) =~ "SYNTHETIC-OUTPUT"
        refute inspect(run.verdict) =~ "SYNTHETIC_OUTPUT"

        if outcome == :queued,
          do: assert(text(List.last(steps(run))) =~ "- AC-3: SYNTHETIC: because.")
      end
    end

    test "evidence, an evaluator or journeys that do not return cost their own stage only",
         %{nurse: nurse} do
      version = published!()
      hung = fn -> exit({:timeout, "SYNTHETIC-OUTPUT"}) end

      for {settings, id, reason} <- [
            {[evidence: fn _run -> hung.() end], "AC-1",
             "no evidence: evidence/4 exited: timeout"},
            {[evidence: fn _run -> {:error, %{__exception__: true}} end], "AC-1",
             "no evidence: %{__exception__: true}"},
            {[evidence: fn _run -> throw("SYNTHETIC-OUTPUT") end], "AC-1",
             "no evidence: evidence/4 threw a value"},
            {[evaluator: AshAgent.Test.HungEvaluator], "AC-1",
             "the check of AC-1 exited: timeout"},
            {[journeys: fn _, _, _ -> hung.() end], "journeys",
             "the journeys could not be run: journeys/4 exited: timeout"}
          ] do
        done_condition(settings)
        ScriptedModel.script!([{:text, ~s({"missing": 0})}])
        run = version |> mission!() |> approved!(nurse) |> start!(nurse)

        assert {:ok, :waiting} = step(run)
        assert %{"verdict" => "insufficient", "criteria" => entries} = reload(run).verdict
        assert %{"reasons" => [^reason]} = Enum.find(entries, &(&1["id"] == id))
        refute inspect(entries) =~ "SYNTHETIC-OUTPUT"
      end
    end

    @tag :capture_log
    test "a check whose process dies is tried three times, and then a person decides",
         %{nurse: nurse} do
      # A linked task that raises takes the judge's process, which is the step's, with it.
      done_condition(
        lease_for: 0,
        judge: fn _criterion, _run, _mission, _opts ->
          fn -> exit(:SYNTHETIC_OUTPUT) end |> Task.async() |> Task.await()
        end
      )

      ScriptedModel.script!(for n <- 1..6, do: {:text, ~s({"missing": #{n}})})
      run = published!() |> mission!(%{criteria: [@judged]}) |> approved!(nurse) |> start!(nurse)

      for n <- 1..3 do
        assert {:died, :SYNTHETIC_OUTPUT} = step_apart(run)
        assert %{status: :running, verdict: nil, step_count: ^n} = reload(run)
        assert %{status: :queued} = Domain.recover_run!(reload(run), machinery())
      end

      assert {:ok, :waiting} = step_apart(run)

      assert %{status: :waiting, blocked_on: :review, step_count: 3, verdict: verdict} =
               run = reload(run)

      assert length(ScriptedModel.requests()) == 3
      assert run.output == %{"value" => %{"missing" => 3}}

      assert %{
               "verdict" => "insufficient",
               "reasons" => [reason],
               "done_condition" => %{"from" => "run"}
             } = verdict

      assert reason =~ "the done-condition was started on 3 answers and finished on none"
      refute inspect(verdict) =~ "SYNTHETIC_OUTPUT"

      # A person's repair starts the count over.
      done_condition([])
      Domain.decide_run!(run, :repair, %{note: "SYNTHETIC: again."}, actor: nurse)
      assert {:ok, :waiting} = step(run)
      assert %{step_count: 4, verdict: %{"criteria" => [%{"id" => "AC-2"}]}} = reload(run)
    end

    @tag :capture_log
    test "a turn with nothing in it is no answer a check was started on", %{nurse: nurse} do
      done_condition(
        judge: fn _criterion, _run, _mission, _opts ->
          fn -> exit(:SYNTHETIC_OUTPUT) end |> Task.async() |> Task.await()
        end
      )

      ScriptedModel.script!([{:text, ~s({"missing": 1})}, {:text, ~s({"missing": 2})}])
      run = published!() |> mission!(%{criteria: [@judged]}) |> approved!(nurse) |> start!(nurse)

      # Two empty turns the model was called again after, with nothing said to it between.
      for seq <- 1..2 do
        Ash.Seed.seed!(AshAgent.Test.Step, %{
          run_id: run.id,
          seq: seq,
          role: :assistant,
          parts: [%{"type" => "text", "text" => " "}],
          tool_calls: []
        })
      end

      Ash.Seed.update!(run, %{step_seq: 2, step_count: 2})

      assert {:died, _reason} = step_apart(run)
      restart!(run)
      assert {:died, _reason} = step_apart(run)
      assert length(ScriptedModel.requests()) == 2
    end

    test "a run without a mission asks the model, however many answers are in its journal",
         %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 9})}])
      published!()
      run = Domain.start_run!(@agent, "SYNTHETIC: check RN-1", %{}, actor: nurse)
      answered!(run, 3)

      assert {:ok, :completed} = step(run)
      assert %{output: %{"value" => %{"missing" => 9}}, verdict: nil} = reload(run)
      assert length(ScriptedModel.requests()) == 1
    end

    test "the verdict names how many answers there were", %{nurse: nurse} do
      run = published!() |> mission!(%{criteria: [@judged]}) |> approved!(nurse) |> start!(nurse)
      answered!(run, 5)

      assert {:ok, :waiting} = step(run)
      assert ScriptedModel.requests() == []
      assert %{verdict: %{"reasons" => [reason]}, output: output} = reload(run)
      assert reason =~ "was started on 5 answers and finished on none"
      assert output == %{"value" => %{"missing" => 5}}
    end

    test "a run that reaches its step limit first waits on it, with no answer and no verdict",
         %{nurse: nurse} do
      run = published!() |> mission!(%{criteria: [@judged]}) |> approved!(nurse) |> start!(nurse)
      answered!(run, 6)

      assert {:ok, :waiting} = step(run)

      assert %{blocked_on: :limit, error_code: "max_steps", output: nil, verdict: nil} =
               reload(run)

      assert run |> steps() |> List.last() |> text() == ~s({"missing": 6})
    end

    test "a check that outlives its lease is tried three times too", %{nurse: nurse} do
      test = self()

      # The sweep comes round while the check runs, and the run is taken from it.
      done_condition(
        lease_for: 0,
        judge: fn _criterion, run, _mission, _opts ->
          send(test, :judged)
          Domain.recover_run!(reload(run), machinery())
          %{"verdict" => "met"}
        end
      )

      ScriptedModel.script!(for n <- 1..6, do: {:text, ~s({"missing": #{n}})})
      run = published!() |> mission!(%{criteria: [@judged]}) |> approved!(nurse) |> start!(nurse)

      for _n <- 1..3 do
        assert {:ok, :superseded} = step(run)
        assert_received :judged
      end

      assert {:ok, :waiting} = step(run)
      refute_received :judged
      assert length(ScriptedModel.requests()) == 3
      assert %{blocked_on: :review, verdict: %{"verdict" => "insufficient"}} = reload(run)
    end

    test "a lease the run cannot take leaves it to a person, and nil is the default",
         %{nurse: nurse} do
      version = published!()
      max = AshAgent.Mission.DoneCondition.max_lease_for()
      test = self()

      judge = fn _criterion, run, _mission, _opts ->
        send(test, {:judged_until, run.lease_expires_at})
        %{"verdict" => "met"}
      end

      for odd <- [-1, max + 1, 1.5, :infinity, "SYNTHETIC-OUTPUT", %{}, [60_000]] do
        done_condition(lease_for: odd, judge: judge)
        ScriptedModel.script!([{:text, ~s({"missing": 0})}])
        run = version |> mission!(%{criteria: [@judged]}) |> approved!(nurse) |> start!(nurse)

        assert {:ok, :waiting} = step(run)

        assert %{status: :waiting, blocked_on: :review, output: %{}, verdict: verdict} =
                 reload(run)

        assert %{"verdict" => "insufficient", "reasons" => [reason]} = verdict
        assert reason =~ "lease_for/2 returned no whole number of milliseconds from 0 to #{max}"
        refute reason =~ "SYNTHETIC-OUTPUT"
        refute_received {:judged_until, _}
        assert %{status: :completed} = Domain.decide_run!(reload(run), :accept, actor: nurse)
      end

      for {lease, ms} <- [
            {nil, AshAgent.Mission.DoneCondition.default_lease_for()},
            {0, 0},
            {max, max}
          ] do
        done_condition(lease_for: lease, judge: judge)
        ScriptedModel.script!([{:text, ~s({"missing": 0})}])
        run = version |> mission!(%{criteria: [@judged]}) |> approved!(nurse) |> start!(nurse)
        before = DateTime.utc_now()

        assert {:ok, :completed} = step(run)
        assert_received {:judged_until, until}
        assert DateTime.diff(until, before, :millisecond) in ms..(ms + 60_000)
      end
    end

    test "the self-check turn comes even when nothing has loaded the done-condition yet",
         %{nurse: nurse} do
      done_condition(self_check_prompt: "SYNTHETIC: check your work against each criterion.")
      ScriptedModel.script!([{:text, ~s({"missing": 0})}, {:text, ~s({"missing": 0})}])
      run = published!() |> mission!() |> approved!(nurse) |> start!(nurse)

      # A fresh VM: the host's done-condition has not been loaded by anything yet.
      :code.purge(AshAgent.Test.DoneCondition)
      :code.delete(AshAgent.Test.DoneCondition)
      refute :code.is_loaded(AshAgent.Test.DoneCondition)

      assert {:ok, :queued} = step(run)
      assert %{self_checked?: true, verdict: nil} = reload(run)
      assert {:ok, :completed} = step(run)
    end

    test "the done-condition runs under a lease of its own, so recover cannot take the run over",
         %{nurse: nurse} do
      test = self()

      done_condition(
        lease_for: 60_000,
        journeys: fn run, _mission, _observed ->
          # The sweep comes round while the check runs.
          send(test, {:recover, Domain.recover_run(reload(run), machinery())})
          {:ok, []}
        end
      )

      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      run = published!() |> mission!() |> approved!(nurse) |> start!(nurse)

      # A claimed lease already spent by the time the answer comes back.
      {:ok, claimed} = Stepper.claim(reload(run), machinery(), lease_for: 0)
      assert {:ok, :completed} = Stepper.run_claimed(claimed, machinery())

      assert_received {:recover, {:error, _not_expired}}

      assert %{status: :completed, lease_expires_at: nil, verdict: %{"verdict" => "met"}} =
               reload(run)
    end

    test "a done-condition lease already lost ends the step superseded, with no check",
         %{nurse: nurse} do
      test = self()

      done_condition(
        journeys: fn _run, _mission, _observed ->
          send(test, :checked)
          {:ok, []}
        end
      )

      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      run = published!() |> mission!() |> approved!(nurse) |> start!(nurse)

      {:ok, claimed} = Stepper.claim(reload(run), machinery(), lease_for: 0)
      {:ok, _queued} = Domain.recover_run(reload(run), machinery())

      assert {:ok, :superseded} = Stepper.run_claimed(claimed, machinery())
      refute_received :checked
      assert %{status: :queued} = reload(run)
    end

    test "a lease lost while the done-condition renews it ends the step superseded, unchecked",
         %{nurse: nurse} do
      test = self()

      done_condition(
        # Another worker takes the run over just as its done-condition asks for its lease.
        lease_for: fn run, _mission ->
          {:ok, _queued} = Domain.recover_run(Domain.get_run!(run.id), machinery())
          60_000
        end,
        evidence: fn run ->
          send(test, :checked)
          {:ok, %{run_id: run.id, answer: %{"missing" => 0}}}
        end
      )

      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      run = published!() |> mission!() |> approved!(nurse) |> start!(nurse)

      {:ok, claimed} = Stepper.claim(reload(run), machinery(), lease_for: 0)

      assert {:ok, :superseded} = Stepper.run_claimed(claimed, machinery())
      refute_received :checked
      assert %{status: :queued, verdict: nil} = reload(run)
    end

    test "deciding a run is a person's act: an automation or an agent run is refused",
         %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])

      run =
        published!()
        |> mission!(%{criteria: [@judged]})
        |> approved!(nurse)
        |> start!(nurse)

      assert {:ok, :waiting} = step(run)
      waiting = reload(run)
      bot = %{automation: "SYNTHETIC-bot", for: nurse}

      assert {:error, %Ash.Error.Forbidden{errors: [%AshAgent.Mission.NotAPerson{} = error]}} =
               Domain.decide_run(waiting, :accept, actor: bot)

      assert Exception.message(error) =~ "decide a run"

      assert {:error, %Ash.Error.Forbidden{errors: [%AshAgent.Mission.NotAPerson{}]}} =
               waiting
               |> Ash.Changeset.for_update(:decide, %{decision: :accept},
                 actor: nurse,
                 context: %{ash_agent: %{run_id: waiting.id}}
               )
               |> Ash.update()

      assert %{status: :waiting} = reload(run)

      decided = Domain.decide_run!(waiting, :accept, actor: nurse)
      assert decided.verdict["decision"]["by"]["type"] in ["person", :person]
    end

    test "a later stage runs only when the earlier found nothing not met", %{nurse: nurse} do
      test = self()

      done_condition(
        journeys: fn _run, _mission, _observed ->
          send(test, :journeys)
          {:ok, [%{"id" => "J-1", "verdict" => "met", "reasons" => ["SYNTHETIC journey passed"]}]}
        end,
        judge: fn criterion, _run, _mission, _opts ->
          send(test, :judged)
          %{"id" => criterion["id"], "verdict" => "met", "reasons" => ["SYNTHETIC: judged"]}
        end
      )

      ScriptedModel.script!([{:text, ~s({"missing": 3})}, {:text, ~s({"missing": 0})}])

      run =
        published!()
        |> mission!(%{criteria: [@observed, @judged]})
        |> approved!(nurse)
        |> start!(nurse)

      assert {:ok, :queued} = step(run)
      refute_received :journeys
      refute_received :judged

      assert {:ok, :completed} = step(run)
      assert_received :journeys
      assert_received :judged

      assert ["AC-1", "J-1", "AC-2"] = Enum.map(reload(run).verdict["criteria"], & &1["id"])
    end

    test "the judge gets the answer and the evidence the observed stage used, gathered once",
         %{nurse: nurse} do
      test = self()

      done_condition(
        evidence: fn run ->
          send(test, :evidence)
          {:ok, %{run_id: run.id, answer: %{"missing" => 0}}}
        end,
        judge: fn criterion, _run, _mission, opts ->
          send(test, {:judged, opts[:output], opts[:evidence]})
          %{"id" => criterion["id"], "verdict" => "met", "reasons" => ["SYNTHETIC: judged"]}
        end
      )

      ScriptedModel.script!([{:text, ~s({"missing": 0})}])

      run =
        published!()
        |> mission!(%{criteria: [@observed, @judged]})
        |> approved!(nurse)
        |> start!(nurse)

      assert {:ok, :completed} = step(run)
      assert_received :evidence
      refute_received :evidence

      assert_received {:judged, %{"value" => %{"missing" => 0}},
                       {:ok, %{answer: %{"missing" => 0}}}}
    end

    test "a judged-only mission still gives its judge the evidence", %{nurse: nurse} do
      test = self()

      done_condition(
        evidence: fn _run -> {:error, "SYNTHETIC: the store is down"} end,
        judge: fn criterion, _run, _mission, opts ->
          send(test, {:judged, opts[:evidence]})
          AshAgent.Mission.DoneCondition.unjudged(criterion)
        end
      )

      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      run = published!() |> mission!(%{criteria: [@judged]}) |> approved!(nurse) |> start!(nurse)

      step(run)
      assert_received {:judged, {:error, "SYNTHETIC: the store is down"}}
    end

    test "a verdict outside the vocabulary, or a check that raises, never passes", %{nurse: nurse} do
      done_condition(evidence: fn _run -> raise "SYNTHETIC: no evidence store" end)
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      run = published!() |> mission!() |> approved!(nurse) |> start!(nurse)

      assert {:ok, :waiting} = step(run)
      assert %{"verdict" => "insufficient", "criteria" => [entry]} = reload(run).verdict
      assert entry["reasons"] == ["no evidence: evidence/4 raised RuntimeError"]
    end

    test "a judge may return the {:ok, entry} / {:error, reason} shape as is", %{nurse: nurse} do
      done_condition(
        judge: fn criterion, _run, _mission, _opts ->
          {:ok, %{"id" => criterion["id"], "verdict" => "met", "reasons" => ["SYNTHETIC"]}}
        end
      )

      version = published!()
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      run = version |> mission!(%{criteria: [@judged]}) |> approved!(nurse) |> start!(nurse)
      assert {:ok, :completed} = step(run)
      assert %{"verdict" => "met"} = reload(run).verdict

      done_condition(
        judge: fn _criterion, _run, _mission, _opts -> {:error, "SYNTHETIC: judge offline"} end
      )

      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      run = version |> mission!(%{criteria: [@judged]}) |> approved!(nurse) |> start!(nurse)
      assert {:ok, :waiting} = step(run)
      assert %{"verdict" => "insufficient", "criteria" => [entry]} = reload(run).verdict
      assert hd(entry["reasons"]) =~ "judge offline"

      # An exception (a stopped acceptance judge) that is returned reads as its message, not its struct.
      done_condition(
        judge: fn _criterion, _run, _mission, _opts ->
          {:error, RuntimeError.exception("SYNTHETIC: the decider timed out")}
        end
      )

      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      run = version |> mission!(%{criteria: [@judged]}) |> approved!(nurse) |> start!(nurse)
      assert {:ok, :waiting} = step(run)
      assert %{"criteria" => [entry]} = reload(run).verdict

      assert entry["reasons"] == [
               "the check could not run: SYNTHETIC: the decider timed out"
             ]
    end

    test "an unknown verdict from the evaluator is insufficient", %{nurse: nurse} do
      defmodule Elixir.AshAgent.MissionTest.Shrug do
        def verdict(_criterion, _evidence), do: %{"verdict" => "probably", "reasons" => []}
      end

      done_condition(evaluator: AshAgent.MissionTest.Shrug)
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      run = published!() |> mission!() |> approved!(nurse) |> start!(nurse)

      assert {:ok, :waiting} = step(run)
      assert %{"verdict" => "insufficient"} = reload(run).verdict
    end

    test "a spent meter of the envelope parks the run until its host extends it", %{nurse: nurse} do
      ScriptedModel.script!([{:text, "many"}, {:text, ~s({"missing": 0})}])

      run =
        published!()
        |> mission!(%{max_output_tokens: 8})
        |> approved!(nurse)
        |> start!(nurse)

      # The answer does not cast: a repair turn, which used the 8 output tokens there were.
      assert {:ok, :queued} = step(run)
      assert %{output_tokens_used: 8, prompt_tokens_used: 40} = reload(run)

      assert {:ok, :waiting} = step(run)
      assert %{blocked_on: :limit, error_code: "envelope_output_tokens"} = parked = reload(run)

      bot = %{automation: "SYNTHETIC-bot", for: nurse}

      assert {:error, %Ash.Error.Forbidden{errors: [%AshAgent.Mission.NotAPerson{}]}} =
               Domain.extend_run_envelope(parked, %{output_tokens: 1_000}, actor: bot)

      assert {:error, %Ash.Error.Forbidden{errors: [%AshAgent.Mission.NotAPerson{}]}} =
               parked
               |> Ash.Changeset.for_update(:extend_envelope, %{output_tokens: 1_000},
                 actor: nurse,
                 context: %{ash_agent: %{run_id: parked.id}}
               )
               |> Ash.update()

      extended = Domain.extend_run_envelope!(parked, %{output_tokens: 8}, actor: nurse)

      assert %{
               status: :queued,
               envelope: %{
                 "output_tokens" => 16,
                 "extensions" => [%{"raised" => %{"output_tokens" => 8}, "by" => by}]
               }
             } = extended

      assert by["type"] in ["person", :person]
      assert {:ok, :completed} = step(run)
    end

    test "a spent tool-calls meter parks the run, with no further model call", %{nurse: nurse} do
      ScriptedModel.script!([
        {:tools, [{"r1", "checks_in_run", %{"input" => %{}}}]},
        {:text, ~s({"missing": 0})}
      ])

      run = published!() |> mission!(%{max_tool_calls: 1}) |> approved!(nurse) |> start!(nurse)

      assert {:ok, :queued} = step(run)
      assert %{tool_call_count: 1} = reload(run)

      assert {:ok, :waiting} = step(run)
      assert %{blocked_on: :limit, error_code: "envelope_tool_calls"} = parked = reload(run)
      assert length(ScriptedModel.requests()) == 1

      # The control: a person extends it, and the run finishes.
      Domain.extend_run_envelope!(parked, %{tool_calls: 1}, actor: nurse)
      assert {:ok, :completed} = step(run)
    end

    test "a spent prompt-tokens meter parks the run, with no further model call",
         %{nurse: nurse} do
      ScriptedModel.script!([{:text, "many"}, {:text, ~s({"missing": 0})}])

      run =
        published!() |> mission!(%{max_prompt_tokens: 40}) |> approved!(nurse) |> start!(nurse)

      # The answer does not cast: a repair turn, after a call that used the 40 there were.
      assert {:ok, :queued} = step(run)
      assert %{prompt_tokens_used: 40} = reload(run)

      assert {:ok, :waiting} = step(run)
      assert %{blocked_on: :limit, error_code: "envelope_prompt_tokens"} = parked = reload(run)
      assert length(ScriptedModel.requests()) == 1

      Domain.extend_run_envelope!(parked, %{prompt_tokens: 100}, actor: nurse)
      assert {:ok, :completed} = step(run)
    end

    test "a run past its mission's deadline makes no model call and ends as timed out",
         %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      run = published!() |> mission!(%{deadline: 60}) |> approved!(nurse) |> start!(nurse)
      assert DateTime.diff(run.deadline_at, DateTime.utc_now()) in 50..60

      run |> reload() |> Ash.Seed.update!(%{deadline_at: ~U[2026-01-01 00:00:00.000000Z]})

      assert {:ok, :failed} = step(run)
      assert %{failure_class: :timeout, error_code: "deadline_passed"} = reload(run)
      assert ScriptedModel.requests() == []
    end

    test "survives its worker dying mid-step: recovered, it finishes against the same approval",
         %{nurse: nurse} do
      on_exit(fn -> Application.delete_env(:ash_agent, :die_reading_in_run) end)

      ScriptedModel.script!([
        {:tools, [{"r1", "checks_in_run", %{"input" => %{}}}]},
        {:die, :worker_killed},
        {:text, ~s({"missing": 0})}
      ])

      mission = published!() |> mission!() |> approved!(nurse)
      run = start!(mission, nurse)

      # The worker dies in the read, after the model's turn is journaled.
      Application.put_env(:ash_agent, :die_reading_in_run, true)
      assert catch_exit(step(run)) == :worker_killed
      assert [%{role: :assistant}] = steps(run)
      restart!(run)

      # And again during the next model call, after the read's result is journaled.
      {pid, ref} = spawn_monitor(fn -> step(run) end)
      assert_receive {:DOWN, ^ref, :process, ^pid, :worker_killed}, 5_000
      restart!(run)

      assert {:ok, :completed} = step(run)
      done = reload(run)

      assert %{
               mission_id: mission_id,
               criteria_lock: "lock-1",
               output: %{"value" => %{"missing" => 0}}
             } =
               done

      assert mission_id == mission.id
      assert %{"verdict" => "met", "criteria_lock" => "lock-1"} = done.verdict
      assert done.approval_digest == mission.approval_digest
      assert [:assistant, :tool, :assistant] = Enum.map(steps(run), & &1.role)
    end
  end

  describe "the default done-condition" do
    test "without an evaluator loaded, every observed criterion is insufficient" do
      mission = %{criteria: [@observed, @judged], criteria_lock: "lock-1"}

      if Code.ensure_loaded?(AshAcceptance.AgentRun.Criterion) do
        :ok
      else
        assert {:ok, verdict} =
                 AshAgent.Mission.DoneCondition.Default.check(%{}, mission, %{"value" => 1}, [])

        assert %{"verdict" => "insufficient", "criteria" => [observed, judged]} = verdict
        assert observed["reasons"] == ["no evaluator for observed criteria is loaded"]
        assert judged["reasons"] == ["no judge is configured: a person decides"]
      end
    end
  end

  describe "the verdict" do
    alias AshAgent.Mission.Verdict

    test "folds not_met over insufficient over review over met; unknown never passes" do
      v = &%{"verdict" => &1}
      assert Verdict.fold([v.("met"), v.("review"), v.("not_met")]) == "not_met"
      assert Verdict.fold([v.("met"), v.("review"), v.("unreachable")]) == "insufficient"
      assert Verdict.fold([v.("met"), v.("review")]) == "review"
      assert Verdict.fold([v.("attested"), v.("met"), v.("retired")]) == "met"
      assert Verdict.fold([v.("met"), v.(nil)]) == "insufficient"
      assert Verdict.fold([v.("retired")]) == "insufficient"
      assert Verdict.fold([]) == "insufficient"
    end
  end

  describe "the verdict event" do
    setup do
      ref = :telemetry_test.attach_event_handlers(self(), [AshAgent.Mission.Verdict.event()])
      on_exit(fn -> :telemetry.detach(ref) end)
      :ok
    end

    test "is emitted when the done-condition moves a run on its verdict", %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 3})}, {:text, ~s({"missing": 0})}])
      run = published!() |> mission!() |> approved!(nurse) |> start!(nurse)
      mission_id = run.mission_id

      assert {:ok, :queued} = step(run)

      assert_received {[:ash_agent, :mission, :verdict], _ref, %{system_time: _},
                       %{
                         verdict: "not_met",
                         outcome: :queued,
                         source: :done_condition,
                         mission_id: ^mission_id,
                         run_id: _
                       }}

      assert {:ok, :completed} = step(run)

      assert_received {[:ash_agent, :mission, :verdict], _ref, _,
                       %{verdict: "met", outcome: :completed, source: :done_condition}}
    end

    test "is emitted when a person decides a run under review", %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])

      run =
        published!()
        |> mission!(%{criteria: [@judged]})
        |> approved!(nurse)
        |> start!(nurse)

      run_id = run.id
      assert {:ok, :waiting} = step(run)

      assert_received {[:ash_agent, :mission, :verdict], _ref, _,
                       %{outcome: :waiting, source: :done_condition}}

      Domain.decide_run!(reload(run), :accept, actor: nurse)

      assert_received {[:ash_agent, :mission, :verdict], _ref, _,
                       %{
                         outcome: :completed,
                         source: :decision,
                         run_id: ^run_id
                       }}
    end

    test "carries identifiers and the verdict only, never the run's content", %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0, "note": "SYNTHETIC-ANSWER-TEXT"})}])
      run = published!() |> mission!() |> approved!(nurse) |> start!(nurse)
      run_id = run.id
      mission_id = run.mission_id

      assert {:ok, :completed} = step(run)

      assert_received {[:ash_agent, :mission, :verdict], _ref, _, metadata}

      assert metadata == %{
               run_id: run_id,
               mission_id: mission_id,
               verdict: "met",
               outcome: :completed,
               source: :done_condition,
               done_condition: "AshAgent.Test.DoneCondition",
               done_condition_from: "run"
             }

      refute inspect(metadata) =~ "SYNTHETIC"
      refute_received {[:ash_agent, :mission, :verdict], _, _, _}
    end

    test "says which done-condition decided, on a person's decision too", %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}, {:text, ~s({"missing": 0})}])

      run =
        published!()
        |> mission!(%{
          criteria: [@judged],
          done_condition: AshAgent.Test.MissionDoneCondition
        })
        |> approved!(nurse)
        |> start!(nurse)

      assert {:ok, :queued} = step(run)
      assert {:ok, :waiting} = step(run)
      Domain.decide_run!(reload(run), :accept, actor: nurse)

      for source <- [:done_condition, :decision] do
        assert_received {[:ash_agent, :mission, :verdict], _ref, _,
                         %{
                           source: ^source,
                           done_condition: "AshAgent.Test.MissionDoneCondition",
                           done_condition_from: "mission"
                         }}
      end
    end

    test "an unknown verdict is emitted as insufficient, never as met", %{nurse: nurse} do
      defmodule Elixir.AshAgent.MissionTest.Hedge do
        def verdict(_criterion, _evidence), do: %{"verdict" => "probably", "reasons" => []}
      end

      done_condition(evaluator: AshAgent.MissionTest.Hedge)
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      run = published!() |> mission!() |> approved!(nurse) |> start!(nurse)

      assert {:ok, :waiting} = step(run)

      assert_received {[:ash_agent, :mission, :verdict], _ref, _,
                       %{verdict: "insufficient", outcome: :waiting}}

      refute_received {[:ash_agent, :mission, :verdict], _, _, _}
    end

    test "a handler that raises neither fails nor changes the run", %{nurse: nurse} do
      id = "raising-verdict-handler-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        id,
        AshAgent.Mission.Verdict.event(),
        fn _event, _measurements, _metadata, _config -> raise "SYNTHETIC handler failure" end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      run = published!() |> mission!() |> approved!(nurse) |> start!(nurse)

      assert {:ok, :completed} = ExUnit.CaptureLog.with_log(fn -> step(run) end) |> elem(0)
      assert %{status: :completed, verdict: %{"verdict" => "met"}} = reload(run)
    end

    test "a decision is emitted once, as the person's verdict", %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])

      run =
        published!()
        |> mission!(%{criteria: [@judged]})
        |> approved!(nurse)
        |> start!(nurse)

      assert {:ok, :waiting} = step(run)
      assert_received {[:ash_agent, :mission, :verdict], _ref, _, %{source: :done_condition}}

      Domain.decide_run!(reload(run), :accept, actor: nurse)

      assert_received {[:ash_agent, :mission, :verdict], _ref, _,
                       %{source: :decision, outcome: :completed}}

      refute_received {[:ash_agent, :mission, :verdict], _, _, _}
    end

    test "a run with no mission emits none", %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"missing": 0})}])
      published!()
      run = Domain.start_run!(@agent, "SYNTHETIC: check RN-1", actor: nurse)

      assert {:ok, :completed} = step(run)
      refute_received {[:ash_agent, :mission, :verdict], _, _, _}
    end
  end
end
