# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.ToolResultTest do
  @moduledoc false
  use AshAgent.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  require Ash.Query

  alias AshAgent.Effects.{Effect, Info}
  alias AshAgent.Invocation.Executor
  alias AshAgent.Run.{Stepper, ToolResult}
  alias AshAgent.Test.{Agents.ScreenedReader, CredentialCheck, Domain, ExecutionIdentity}
  alias AshAgent.Test.{Invocation, Run, ScriptedModel}
  alias AshAgent.Test.ResultChecks.{Judge, Misbehaving}

  @agent "clinic.screened_reader"

  setup do
    on_exit(fn ->
      ExecutionIdentity.restore()
      Judge.reset()
    end)

    Judge.reset()
    ScriptedModel.script!([])
    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}
    ExecutionIdentity.grant_start(nurse.id, @agent)

    ScreenedReader |> Domain.register_agent!() |> Domain.publish_agent_version!()
    %{nurse: nurse}
  end

  defp machinery, do: [actor: %{id: "machinery"}]
  defp start!(nurse), do: Domain.start_run!(@agent, "SYNTHETIC: what is on file?", actor: nurse)
  defp step(run), do: Stepper.step(Run, run.id, machinery())
  defp reload(run), do: Domain.get_run!(run.id)

  defp steps(run),
    do: Domain.list_steps!(query: [filter: [run_id: run.id], sort: [seq: :asc]])

  defp tool_contents(run),
    do: for(%{role: :tool, parts: [part]} <- steps(run), do: part["content"])

  # What the model read for its tool calls in its latest request.
  defp seen_by_model do
    ScriptedModel.requests()
    |> List.last()
    |> Map.fetch!(:messages)
    |> Enum.filter(&(&1.role == :tool))
    |> Enum.map(fn message -> Enum.map_join(message.content, & &1.text) end)
  end

  defp read_then_answer(tool, input \\ %{}),
    do: [{:tools, [{"call_r", tool, %{"input" => input}}]}, {:text, ~s({"seen": 1})}]

  defp expire_lease!(run) do
    past = DateTime.add(DateTime.utc_now(), -60, :second)

    {1, _} =
      Repo.update_all(
        from(r in "agent_runs", where: r.id == type(^run.id, Ecto.UUID)),
        set: [lease_expires_at: past]
      )

    :ok
  end

  describe "a result check on an in-loop read" do
    test "passes a result it does not object to, unchanged", %{nurse: nurse} do
      Ash.Seed.seed!(CredentialCheck, %{licence_number: "RN-ON-FILE"})
      ScriptedModel.script!(read_then_answer("credential_check_screened"))
      run = start!(nurse)

      assert {:ok, :queued} = step(run)
      assert [content] = tool_contents(run)
      assert content =~ "RN-ON-FILE"
      refute content =~ "withheld"

      assert {:ok, :completed} = step(run)
      assert [seen] = seen_by_model()
      assert seen == content
    end

    test "withholds a result it refuses: the model reads why, never the result",
         %{nurse: nurse} do
      Ash.Seed.seed!(CredentialCheck, %{licence_number: "RN-ON-FILE"})
      Ash.Seed.seed!(CredentialCheck, %{licence_number: "WITHHELD-7"})
      ScriptedModel.script!(read_then_answer("credential_check_screened"))
      run = start!(nurse)

      assert {:ok, :queued} = step(run)
      assert [content] = tool_contents(run)
      refute content =~ "WITHHELD-7"
      refute content =~ "RN-ON-FILE"

      assert %{
               "error" => "result withheld",
               "code" => "result_check",
               "check" => "AshAgent.Test.ResultChecks.NoWithheld",
               "reason" => "a withheld licence is not shown"
             } = Jason.decode!(content)

      # The run goes on: the model reads the refusal and answers.
      assert {:ok, :completed} = step(run)
      assert seen_by_model() == [content]
    end

    test "a read run again after its worker died is checked like the first",
         %{nurse: nurse} do
      Ash.Seed.seed!(CredentialCheck, %{licence_number: "WITHHELD-7"})
      ScriptedModel.script!(read_then_answer("credential_check_screened"))
      run = start!(nurse)

      # The worker dies after the model's call is recorded, before the read's result is.
      Application.put_env(:ash_agent, :die_reading_screened, true)
      on_exit(fn -> Application.delete_env(:ash_agent, :die_reading_screened) end)
      assert catch_exit(step(run)) == :worker_killed
      assert [%{role: :assistant}] = steps(run)

      expire_lease!(run)
      assert %{status: :queued} = Domain.recover_run!(reload(run), machinery())
      assert {:ok, :completed} = step(run)

      assert [content] = tool_contents(run)
      refute content =~ "WITHHELD-7"
      assert %{"code" => "result_check"} = Jason.decode!(content)
      assert seen_by_model() == [content]
      assert length(ScriptedModel.requests()) == 2
    end
  end

  describe "a verifier question on an in-loop read" do
    test "a met verdict passes the result unchanged", %{nurse: nurse} do
      Ash.Seed.seed!(CredentialCheck, %{licence_number: "RN-ON-FILE"})
      Judge.set("met")
      ScriptedModel.script!(read_then_answer("credential_check_judged", %{"about" => "Dana"}))
      run = start!(nurse)

      assert {:ok, :queued} = step(run)
      assert [content] = tool_contents(run)
      assert content =~ "RN-ON-FILE"

      # The judge was asked the declared question over the result, against the input.
      assert [{criterion, evidence}] = Judge.calls()

      assert criterion["question"] ==
               "Every check listed is about the clinician asked about."

      assert criterion["id"] == "AshAgent.Test.CredentialCheck.judged.verify"
      assert evidence["request"] == %{"about" => "Dana"}
      assert [%{"licence_number" => "RN-ON-FILE"}] = evidence["result"]
    end

    for verdict <- ~w(not_met review insufficient) do
      test "a #{verdict} verdict withholds the result when it declares on_low: :reject",
           %{nurse: nurse} do
        Ash.Seed.seed!(CredentialCheck, %{licence_number: "RN-ON-FILE"})
        Judge.set(unquote(verdict))
        ScriptedModel.script!(read_then_answer("credential_check_judged"))
        run = start!(nurse)

        assert {:ok, :queued} = step(run)
        assert [content] = tool_contents(run)
        refute content =~ "RN-ON-FILE"

        assert %{
                 "error" => "result withheld",
                 "code" => "verify_with",
                 "verdict" => unquote(verdict),
                 "question" => "Every check listed is about the clinician asked about."
               } = Jason.decode!(content)
      end
    end

    test "a judge that raises is insufficient, and never passes", %{nurse: nurse} do
      Ash.Seed.seed!(CredentialCheck, %{licence_number: "RN-ON-FILE"})
      Judge.set(:raise)
      ScriptedModel.script!(read_then_answer("credential_check_judged"))
      run = start!(nurse)

      assert {:ok, :queued} = step(run)
      assert [content] = tool_contents(run)
      refute content =~ "RN-ON-FILE"
      assert %{"verdict" => "insufficient"} = Jason.decode!(content)
    end

    test "a result judged once is read back from the journal, not judged again",
         %{nurse: nurse} do
      Ash.Seed.seed!(CredentialCheck, %{licence_number: "RN-ON-FILE"})
      Judge.set("not_met")
      ScriptedModel.script!(read_then_answer("credential_check_judged"))
      run = start!(nurse)

      assert {:ok, :queued} = step(run)
      [content] = tool_contents(run)

      # Whatever the judge would say now, the model reads what was judged.
      Judge.set("met")
      assert {:ok, :completed} = step(run)
      assert length(Judge.calls()) == 1
      assert seen_by_model() == [content]
      assert %{"verdict" => "not_met"} = Jason.decode!(hd(seen_by_model()))
    end

    test "on_low: :flag shows a low verdict beside the result", %{nurse: nurse} do
      Ash.Seed.seed!(CredentialCheck, %{licence_number: "RN-ON-FILE"})
      Judge.set("review")
      ScriptedModel.script!(read_then_answer("credential_check_flagged"))
      run = start!(nurse)

      assert {:ok, :queued} = step(run)
      assert [content] = tool_contents(run)

      assert %{
               "result" => [%{"licence_number" => "RN-ON-FILE"}],
               "verification" => %{
                 "question" => "The checks listed are current.",
                 "verdict" => "review",
                 "reasons" => ["SYNTHETIC: judged review"]
               }
             } = Jason.decode!(content)
    end

    test "on_low: :flag leaves a met result as it was", %{nurse: nurse} do
      Ash.Seed.seed!(CredentialCheck, %{licence_number: "RN-ON-FILE"})
      Judge.set("met")
      ScriptedModel.script!(read_then_answer("credential_check_flagged"))
      run = start!(nurse)

      assert {:ok, :queued} = step(run)
      assert [content] = tool_contents(run)
      assert [%{"licence_number" => "RN-ON-FILE"}] = Jason.decode!(content)
    end

    test "on_low: :record passes a low result and hands the verdict to the recorder",
         %{nurse: nurse} do
      Ash.Seed.seed!(CredentialCheck, %{licence_number: "RN-ON-FILE"})
      Judge.set("not_met")
      ScriptedModel.script!(read_then_answer("credential_check_recorded"))
      run = start!(nurse)

      assert {:ok, :queued} = step(run)
      assert [content] = tool_contents(run)
      assert [%{"licence_number" => "RN-ON-FILE"}] = Jason.decode!(content)

      run_id = run.id
      assert_received {:verify_with_recorded, entry, source}
      assert %{"verdict" => "not_met", "low" => true, "action" => "recorded"} = entry
      assert entry["lineage"] == %{run_id: run_id}
      assert source.actor == %{id: nurse.id}
    end
  end

  describe "a result check on a governed call" do
    defp board_call(licence),
      do:
        {:tools,
         [
           {"call_b", "credential_check_board_status",
            %{"input" => %{"licence_number" => licence}}}
         ]}

    defp execute_all!(run) do
      Invocation
      |> Ash.Query.filter(run_id == ^run.id)
      |> Ash.read!()
      |> Enum.each(fn row ->
        {:ok, :succeeded} = Executor.execute(Invocation, row.id, machinery())
      end)
    end

    test "passes a result it does not object to", %{nurse: nurse} do
      ScriptedModel.script!([board_call("RN-ON-FILE"), {:text, ~s({"seen": 1})}])
      run = start!(nurse)

      assert {:ok, :waiting} = step(run)
      execute_all!(run)
      assert {:ok, :completed} = step(run)

      assert [content] = tool_contents(run)

      assert %{"value" => %{"licence_number" => "RN-ON-FILE", "status" => "listed"}} =
               Jason.decode!(content)
    end

    test "withholds a result it refuses; the effect ran once and is not run again",
         %{nurse: nurse} do
      ScriptedModel.script!([board_call("WITHHELD-7"), {:text, ~s({"seen": 1})}])
      run = start!(nurse)

      assert {:ok, :waiting} = step(run)
      execute_all!(run)
      assert {:ok, :completed} = step(run)

      assert [content] = tool_contents(run)
      refute content =~ "WITHHELD-7"
      assert %{"code" => "result_check"} = Jason.decode!(content)
      assert seen_by_model() == [content]

      assert [%{status: :succeeded}] =
               Invocation |> Ash.Query.filter(run_id == ^run.id) |> Ash.read!()
    end
  end

  describe "checks that do not rule" do
    defp tool(effect) do
      %{
        name: "credential_check_screened",
        target: "AshAgent.Test.CredentialCheck.screened",
        resolved: %{
          resource: CredentialCheck,
          action: Ash.Resource.Info.action(CredentialCheck, :screened),
          effect: effect
        }
      }
    end

    defp screened, do: Info.effect(CredentialCheck, :screened)
    defp context, do: %{actor: %{id: "nurse"}, tenant: nil, context: %{}}

    test "a check that passes leaves the content as it was" do
      effect = %{screened() | result_checks: [{Misbehaving, []}]}
      assert {:ok, ~s([{"a":1}])} = ToolResult.screen(tool(effect), %{}, ~s([{"a":1}]), context())
    end

    test "a check that raises withholds the result, without its message" do
      effect = %{screened() | result_checks: [{Misbehaving, raise: true}]}
      assert {:error, content} = ToolResult.screen(tool(effect), %{}, ~s([{"a":1}]), context())

      assert %{"code" => "result_check", "reason" => "the check raised ArgumentError"} =
               Jason.decode!(content)

      refute content =~ "SYNTHETIC"
    end

    for answer <- [nil, true, {:reject, :not_text}, {:replace, "x"}] do
      test "a check that answers #{inspect(answer)} withholds the result" do
        effect = %{
          screened()
          | result_checks: [{Misbehaving, answer: unquote(Macro.escape(answer))}]
        }

        assert {:error, content} = ToolResult.screen(tool(effect), %{}, ~s([{"a":1}]), context())
        assert %{"reason" => "the check gave no ruling"} = Jason.decode!(content)
      end
    end

    test "a check module that is not there withholds the result" do
      effect = %{screened() | result_checks: [NoSuchCheck]}
      assert {:error, content} = ToolResult.screen(tool(effect), %{}, ~s([{"a":1}]), context())
      assert %{"code" => "result_check"} = Jason.decode!(content)
    end

    test "a declaration with no checks leaves the content untouched, even if it is not JSON" do
      effect = Info.effect(CredentialCheck, :read)
      assert {:ok, "not json"} = ToolResult.screen(tool(effect), %{}, "not json", context())
    end
  end

  describe "the declaration" do
    test "checks and a verifier question are part of the target's digest" do
      plain = Info.effect(CredentialCheck, :read) |> Effect.to_map()
      refute Map.has_key?(plain, "result_checks")
      refute Map.has_key?(plain, "verify_with")

      screened = Info.effect(CredentialCheck, :screened) |> Effect.to_map()
      assert screened["result_checks"] == ["AshAgent.Test.ResultChecks.NoWithheld"]

      judged = Info.effect(CredentialCheck, :judged) |> Effect.to_map()

      assert judged["verify_with"] == %{
               "question" => "Every check listed is about the clinician asked about.",
               "id" => nil,
               "version" => 1,
               "against" => ["about"],
               "on_low" => "reject",
               "judge" => "AshAgent.Test.ResultChecks.Judge"
             }
    end
  end
end
