# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.PrepareMessagesTest do
  @moduledoc false
  use AshAgent.DataCase, async: false

  alias AshAgent.Run.Stepper
  alias AshAgent.Test.{Agents.CheckReader, Domain, ExecutionIdentity, Run, ScriptedModel}

  @agent "clinic.check_reader"

  setup do
    on_exit(fn ->
      ExecutionIdentity.restore()
      Application.delete_env(:ash_agent, :test_prepare)
    end)

    ScriptedModel.script!([{:text, "SYNTHETIC: done"}])
    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}
    ExecutionIdentity.grant_start(nurse.id, @agent)

    CheckReader |> Domain.register_agent!() |> Domain.publish_agent_version!()
    run = Domain.start_run!(@agent, "SYNTHETIC: check RN-1", actor: nurse)
    %{run: run, nurse: nurse}
  end

  defp step(run), do: Stepper.step(Run, run.id, actor: %{id: "machinery"})
  defp reload(run), do: Domain.get_run!(run.id)
  defp prepare(fun), do: Application.put_env(:ash_agent, :test_prepare, fun)

  defp journal(run),
    do: Domain.list_steps!(query: [filter: [run_id: run.id], sort: [seq: :asc]])

  test "a host's {:fail, ...} fails the run before the model is called", %{run: run} do
    prepare(fn _run, _messages -> {:fail, :permanent, "loop_repeat", "the same call 5 times"} end)

    assert {:ok, :failed} = step(run)

    failed = reload(run)
    assert failed.status == :failed
    assert failed.failure_class == :permanent
    assert failed.error_code == "loop_repeat"
    assert ScriptedModel.requests() == []
  end

  test "the host's failure class is kept when the package knows it", %{run: run} do
    prepare(fn _run, _messages -> {:fail, :budget, "context_full", "no room left"} end)

    assert {:ok, :failed} = step(run)
    assert %{failure_class: :budget, error_code: "context_full"} = reload(run)
  end

  test "a class the package does not know counts as permanent", %{run: run} do
    prepare(fn _run, _messages -> {:fail, :made_up, "stalled", "nothing moves"} end)

    assert {:ok, :failed} = step(run)
    assert %{failure_class: :permanent, error_code: "stalled"} = reload(run)
  end

  test "the model sees the messages the host returns, and the journal never holds them", %{
    run: run
  } do
    prepare(fn _run, messages ->
      {:ok, messages ++ [ReqLLM.Context.user("SYNTHETIC steering note")]}
    end)

    assert {:ok, _outcome} = step(run)

    [request] = ScriptedModel.requests()
    last = List.last(request.messages)
    assert last.role == :user
    assert Enum.map_join(last.content, & &1.text) == "SYNTHETIC steering note"

    refute Enum.any?(journal(run), fn row -> inspect(row.parts) =~ "steering note" end)
  end

  # A host that opts in to prepare_messages opts in to its guards: when the callback cannot
  # answer, the run stops before the model call, as a failure that says so.
  test "a callback that raises fails the run before the model is called", %{run: run} do
    prepare(fn _run, _messages -> raise "SYNTHETIC boom" end)

    ExUnit.CaptureLog.capture_log(fn -> assert {:ok, :failed} = step(run) end)

    assert %{status: :failed, failure_class: :permanent, error_code: "prepare_messages_raised"} =
             reload(run)

    assert ScriptedModel.requests() == []
  end

  test "a callback that throws or exits fails the run the same way", %{run: run} do
    prepare(fn _run, _messages -> throw(:nope) end)
    ExUnit.CaptureLog.capture_log(fn -> assert {:ok, :failed} = step(run) end)
    assert %{error_code: "prepare_messages_raised"} = reload(run)
    assert ScriptedModel.requests() == []
  end

  for {name, answer} <- [
        {"an unknown answer", :nonsense},
        {"an empty conversation", {:ok, []}},
        {"messages that are not messages", {:ok, [%{role: :user, content: "x"}]}},
        {"a conversation that is not a list", {:ok, :messages}},
        {"a failure with no code", {:fail, :permanent, nil, "why"}},
        {"a park on what is not a park reason", {:park, :lunch, "SYNTHETIC: away"}},
        {"a park on a reason only the package sets", {:park, :review, "SYNTHETIC: look"}},
        {"a park with no reason", {:park, :needs_person, nil}},
        {"a park with no blocked_on", {:park, "SYNTHETIC: stuck"}}
      ] do
    test "#{name} fails the run closed: the model is not called", %{run: run} do
      answer = unquote(Macro.escape(answer))
      prepare(fn _run, _messages -> answer end)

      ExUnit.CaptureLog.capture_log(fn -> assert {:ok, :failed} = step(run) end)

      assert %{status: :failed, error_code: "prepare_messages_invalid"} = reload(run)
      assert ScriptedModel.requests() == []
    end
  end

  test "a runtime without the callback is unchanged", %{run: run} do
    Application.delete_env(:ash_agent, :test_prepare)
    assert {:ok, _outcome} = step(run)
    assert length(ScriptedModel.requests()) == 1
  end

  # Five identical reads in one turn: the guards fail the step after it.
  defp loops! do
    calls = for n <- 1..5, do: {"call_#{n}", "credential_check_read", %{}}
    ScriptedModel.script!([{:tools, calls}])
  end

  @note "SYNTHETIC: the register is fixed; read it once and answer."

  test "a run a loop guard failed is continued with a note the model gets to read", %{
    run: run,
    nurse: nurse
  } do
    prepare(fn _run, messages -> AshAgent.Loop.prepare_messages(messages) end)
    loops!()

    assert {:ok, :queued} = step(run)
    assert {:ok, :failed} = step(run)
    assert %{error_code: "loop_repeat"} = reload(run)

    continuation = Domain.continue_run!(run.id, @note, actor: nurse)
    ScriptedModel.script!([{:text, ~s({"missing": 0})}])

    assert {:ok, :completed} = step(continuation)
    assert [_request] = ScriptedModel.requests()
  end

  test "a run parked on a loop guard and resumed with a note reaches the model", %{
    run: run,
    nurse: nurse
  } do
    prepare(fn _run, messages ->
      case AshAgent.Loop.prepare_messages(messages) do
        {:fail, :permanent, code, _reason} -> {:park, :needs_person, code}
        ok -> ok
      end
    end)

    loops!()

    assert {:ok, :queued} = step(run)
    assert {:ok, :waiting} = step(run)
    assert %{blocked_reason: "loop_repeat"} = reload(run)

    assert {:ok, _} = Domain.resume_run(reload(run), %{note: @note}, actor: nurse)
    ScriptedModel.script!([{:text, ~s({"missing": 0})}])

    assert {:ok, :completed} = step(run)
    assert [_request] = ScriptedModel.requests()
  end

  test "AshAgent.Loop.prepare_messages/2 is a ready callback answer", %{run: run} do
    prepare(fn _run, messages -> AshAgent.Loop.prepare_messages(messages) end)

    assert {:ok, _outcome} = step(run)
    assert length(ScriptedModel.requests()) == 1
  end
end
