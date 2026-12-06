# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.ToolArgumentsTest do
  @moduledoc """
  A tool call whose arguments cannot be read is answered, and the run goes on. Every
  model reply here is synthetic and scripted; nothing reaches a network.
  """
  use AshAgent.DataCase, async: false

  require Ash.Query

  alias AshAgent.Invocation.Executor
  alias AshAgent.Run.{Stepper, Toolset}
  alias AshAgent.Test.{Agents.CheckReader, Domain, ExecutionIdentity, ScriptedModel}
  alias AshAgent.Test.{CredentialCheck, Invocation, Run}

  @agent "clinic.check_reader"
  @record "credential_check_record"
  @read "credential_check_read"

  setup do
    on_exit(fn -> ExecutionIdentity.restore() end)

    ScriptedModel.script!([])
    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}
    ExecutionIdentity.grant_start(nurse.id, @agent)
    %{nurse: nurse}
  end

  defp machinery, do: [actor: %{id: "machinery"}]

  defp start!(nurse) do
    CheckReader |> Domain.register_agent!() |> Domain.publish_agent_version!(%{})
    Domain.start_run!(@agent, "SYNTHETIC: what is missing for clinician RN-1?", actor: nurse)
  end

  defp step(run), do: Stepper.step(Run, run.id, machinery())

  defp invocations(run),
    do:
      Invocation
      |> Ash.Query.filter(run_id == ^run.id)
      |> Ash.Query.sort(invocation_key: :asc)
      |> Ash.read!()

  defp execute!(row), do: {:ok, :succeeded} = Executor.execute(Invocation, row.id, machinery())

  defp text(message), do: Enum.map_join(message.content, & &1.text)

  defp tool_message(request, id),
    do: Enum.find(request.messages, &(&1.role == :tool and &1.tool_call_id == id))

  defp refusal(request, id), do: request |> tool_message(id) |> text() |> Jason.decode!()

  defp good_input, do: %{"licence_number" => "RN-1", "clinician_name" => "SYNTHETIC Dana Reyes"}

  # The garbled shape a model served through an aggregator sent: `input` as a string of
  # almost-JSON, with a stray fragment in it.
  @garbled ~s({"licence_number" string="false">200, "clinician_name": "SYNTHETIC Dana Reyes"})

  describe "a governed call whose arguments cannot be read" do
    test "input as a string of malformed JSON is refused; the run goes on and nothing is requested",
         %{nurse: nurse} do
      ScriptedModel.script!([
        {:tools, [{"call_bad", @record, %{"input" => @garbled}}]},
        {:text, ~s({"recorded": 0})}
      ])

      run = start!(nurse)

      # Before the fix the step's write was refused (`args` was a string, not a map) and
      # the run failed as `rejected` (`invalid`). Now the call is answered, nothing is
      # waited for, and the run is queued to read the answer.
      assert {:ok, :queued} = step(run)
      assert %{status: :queued} = Domain.get_run!(run.id)
      assert {:ok, :completed} = step(run)
      assert %{status: :completed} = Domain.get_run!(run.id)
      assert invocations(run) == []

      [_first, second] = ScriptedModel.requests()

      assert %{"error" => "not run: rejected", "code" => code, "errors" => [error]} =
               refusal(second, "call_bad")

      assert code =~ "invalid_arguments"
      assert error["path"] == "input"
      assert error["message"] =~ "not valid JSON"
      assert error["message"] =~ "Resend `input` as a JSON object"
    end

    test "input as a string that holds JSON is refused too: the object itself is asked for",
         %{nurse: nurse} do
      ScriptedModel.script!([
        {:tools, [{"call_str", @record, %{"input" => Jason.encode!(good_input())}}]},
        {:text, ~s({"recorded": 0})}
      ])

      run = start!(nurse)
      assert {:ok, :queued} = step(run)
      assert invocations(run) == []
      assert {:ok, :completed} = step(run)

      [_first, second] = ScriptedModel.requests()
      assert %{"errors" => [%{"message" => message}]} = refusal(second, "call_str")
      assert message =~ "a string holding JSON"
      assert message =~ "not a JSON-encoded string"
    end

    test "input as a list is refused", %{nurse: nurse} do
      ScriptedModel.script!([
        {:tools, [{"call_list", @record, %{"input" => ["RN-1"]}}]},
        {:text, ~s({"recorded": 0})}
      ])

      run = start!(nurse)
      assert {:ok, :queued} = step(run)
      assert invocations(run) == []
      assert {:ok, :completed} = step(run)

      [_first, second] = ScriptedModel.requests()
      assert %{"errors" => [%{"message" => message}]} = refusal(second, "call_list")
      assert message =~ "was a list"
    end

    test "a call with a bad input beside a good one: the good one runs, the bad one is refused",
         %{nurse: nurse} do
      ScriptedModel.script!([
        {:tools,
         [
           {"call_bad", @record, %{"input" => @garbled}},
           {"call_ok", @record, %{"input" => good_input()}}
         ]},
        {:text, ~s({"recorded": 1})}
      ])

      run = start!(nurse)

      # The good call is an invocation the run waits for; the bad one is already answered.
      assert {:ok, :waiting} = step(run)
      assert [row] = invocations(run)
      assert row.tool_call_id == "call_ok"
      assert row.status == :ready

      execute!(row)
      assert {:ok, :completed} = step(run)

      [_first, second] = ScriptedModel.requests()
      assert %{"error" => "not run: rejected"} = refusal(second, "call_bad")
      assert second |> tool_message("call_ok") |> text() =~ "AshAgent.Test.CredentialCheck"
    end
  end

  describe "arguments sent flat, with no input" do
    test "are read as the action's inputs when every key is one of them", %{nurse: nurse} do
      ScriptedModel.script!([
        {:tools, [{"call_flat", @record, good_input()}]},
        {:text, ~s({"recorded": 1})}
      ])

      run = start!(nurse)
      assert {:ok, :waiting} = step(run)

      assert [row] = invocations(run)
      assert row.status == :ready
      assert row.args == good_input()
    end

    test "a key that is not an input refuses the call and names the input wrapper",
         %{nurse: nurse} do
      ScriptedModel.script!([
        {:tools, [{"call_stray", @record, Map.put(good_input(), "shoe_size", 9)}]},
        {:text, ~s({"recorded": 0})}
      ])

      run = start!(nurse)
      assert {:ok, :queued} = step(run)
      assert invocations(run) == []
      assert {:ok, :completed} = step(run)

      [_first, second] = ScriptedModel.requests()
      assert %{"errors" => [%{"message" => message}]} = refusal(second, "call_stray")
      assert message =~ ~s("shoe_size")
      assert message =~ ~s(under "input")
    end

    test "an in-loop read is read the same way", %{nurse: nurse} do
      Ash.Seed.seed!(CredentialCheck, %{licence_number: "RN-VISIBLE"})

      ScriptedModel.script!([
        {:tools, [{"call_r", @read, %{"input" => "oops"}}]},
        {:text, ~s({"seen": 0})}
      ])

      run = start!(nurse)
      assert {:ok, :queued} = step(run)
      assert {:ok, :completed} = step(run)

      [_first, second] = ScriptedModel.requests()
      assert second |> tool_message("call_r") |> text() =~ "must be a JSON object"
    end
  end

  describe "Toolset.normalize/2" do
    # A tool as the toolset builds one, for the parts normalize reads.
    defp tool do
      %{
        inputs: MapSet.new(["licence_number", "clinician_name", "limit"]),
        controls: MapSet.new(["limit", "offset"]),
        resolved: %{action: %{type: :create}, resource: CredentialCheck}
      }
    end

    test "arguments that are valid are returned as they are" do
      args = %{"input" => good_input()}
      assert Toolset.normalize(tool(), args) == {:ok, args}
      assert Toolset.normalize(tool(), Jason.encode!(args)) == {:ok, args}
    end

    test "no arguments at all, null or blank, is no inputs" do
      for empty <- [nil, "", "  ", %{}, "{}"] do
        assert Toolset.normalize(tool(), empty) == {:ok, %{"input" => %{}}}
      end

      assert Toolset.normalize(tool(), %{"input" => nil}) == {:ok, %{"input" => %{}}}
    end

    test "arguments that are not a JSON object are refused, and nothing raises" do
      for bad <- ["not json at all", "[1, 2]", "42", "\"text\"", 42, [1, 2], :atom, 1.5, {:a, 1}] do
        assert {:error, [message]} = Toolset.normalize(tool(), bad)
        assert message =~ ~s(under "input")
      end
    end

    test "an input that is not an object is refused with what it was" do
      assert {:error, [m]} = Toolset.normalize(tool(), %{"input" => @garbled})
      assert m =~ "not valid JSON"

      assert {:error, [m]} = Toolset.normalize(tool(), %{"input" => ~s({"a": 1})})
      assert m =~ "string holding JSON"

      assert {:error, [m]} = Toolset.normalize(tool(), %{"input" => [1]})
      assert m =~ "a list"

      assert {:error, [m]} = Toolset.normalize(tool(), %{"input" => 7})
      assert m =~ "a number"

      assert {:error, [m]} = Toolset.normalize(tool(), %{"input" => true})
      assert m =~ "a boolean"
    end

    test "flat inputs move under input, beside the controls that stay at the top" do
      flat = Map.merge(good_input(), %{"offset" => 5})

      assert Toolset.normalize(tool(), flat) ==
               {:ok, %{"input" => good_input(), "offset" => 5}}
    end

    test "a name that is both an input and a control stays a control" do
      assert Toolset.normalize(tool(), %{"limit" => 10}) ==
               {:ok, %{"input" => %{}, "limit" => 10}}
    end

    test "flat keys of no meaning are refused, not guessed around" do
      assert {:error, [message]} =
               Toolset.normalize(tool(), %{"licence_number" => "RN-1", "foo" => 1})

      assert message =~ ~s("foo")

      # Nothing is read as an input when none of the keys is one.
      assert {:error, [_]} = Toolset.normalize(tool(), %{"foo" => 1})
    end

    test "refusal/1 reads like a request the invocation itself refused" do
      assert %{
               "error" => "not run: rejected",
               "code" => "invalid_arguments: one two",
               "errors" => [
                 %{"path" => "input", "message" => "one"},
                 %{"path" => "input", "message" => "two"}
               ]
             } = Jason.decode!(Toolset.refusal(["one", "two"]))

      assert byte_size(Jason.decode!(Toolset.refusal([String.duplicate("x", 500)]))["code"]) ==
               256
    end

    test "args/2 keeps returning a map: the inputs, or none when the arguments cannot be read" do
      assert Toolset.args(tool(), %{"input" => good_input()}) == good_input()
      assert Toolset.args(tool(), %{"input" => @garbled}) == %{}
      assert Toolset.args(tool(), "not json") == %{}
    end
  end
end
