# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.ToolArgumentsTest do
  @moduledoc """
  A tool call whose arguments cannot be read is answered, and the run goes on. Every
  model reply here is synthetic and scripted; nothing reaches a network.
  """
  use AshAgent.DataCase, async: false

  import ExUnit.CaptureLog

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

  describe "calls found after a step (the results path)" do
    # A worker that died after the model's turn was recorded and before its calls were:
    # the next step finds the calls in the journal with no invocation, and settles them.
    defp journal_calls!(run, calls) do
      {:ok, due} = Stepper.due(Run, run.id, machinery())
      {:ok, claimed} = Stepper.claim(due, machinery())

      parts =
        for {id, arguments} <- calls,
            do: %{
              "type" => "tool_call",
              "id" => id,
              "name" => @record,
              "arguments" => arguments
            }

      step = %{
        role: :assistant,
        parts: [%{"type" => "step"} | parts],
        tool_calls: for({id, _} <- calls, do: %{"id" => id, "name" => @record})
      }

      {:ok, _} =
        Domain.record_step(
          claimed,
          %{epoch: claimed.lease_epoch, outcome: :queued, steps: [step]},
          machinery()
        )

      :ok
    end

    test "arguments that cannot be read are answered there too, never requested", %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"recorded": 0})}])
      run = start!(nurse)

      journal_calls!(run, [
        {"call_bad", Jason.encode!(%{"input" => @garbled})},
        {"call_ok", Jason.encode!(%{"input" => good_input()})}
      ])

      assert {:ok, :waiting} = step(run)
      assert [row] = invocations(run)
      assert row.tool_call_id == "call_ok"
      assert row.args == good_input()

      execute!(row)
      assert {:ok, :completed} = step(run)

      [request] = ScriptedModel.requests()
      assert %{"error" => "not run: rejected"} = refusal(request, "call_bad")
    end

    test "every call refused there: nothing is requested and the model reads why", %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"recorded": 0})}])
      run = start!(nurse)
      journal_calls!(run, [{"call_bad", "{not json"}, {"call_list", ~s({"input": [1]})}])
      assert {:ok, :completed} = step(run)
      assert invocations(run) == []

      [request] = ScriptedModel.requests()
      assert %{"errors" => [%{"message" => m1}]} = refusal(request, "call_bad")
      assert m1 =~ "not valid JSON"
      assert %{"errors" => [%{"message" => m2}]} = refusal(request, "call_list")
      assert m2 =~ "a list"
    end

    test "flat arguments are read there exactly as on the finish path", %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"recorded": 0})}])
      run = start!(nurse)
      journal_calls!(run, [{"call_flat", Jason.encode!(good_input())}])

      assert {:ok, :waiting} = step(run)
      assert [%{args: args}] = invocations(run)
      assert args == good_input()
    end
  end

  describe "a refused call is bounded and counted" do
    test "refused calls count toward the run's tool calls, like requested ones", %{nurse: nurse} do
      ScriptedModel.script!([
        {:tools,
         [{"call_a", @record, %{"input" => @garbled}}, {"call_b", @record, %{"input" => [1]}}]},
        {:text, ~s({"recorded": 0})}
      ])

      run = start!(nurse)
      assert {:ok, :queued} = step(run)
      assert %{tool_call_count: 2} = Domain.get_run!(run.id)
    end

    test "a model that only sends unreadable calls is stopped by the run's step limit",
         %{nurse: nurse} do
      ScriptedModel.script!(
        for n <- 1..20, do: {:tools, [{"call_#{n}", @record, %{"input" => @garbled}}]}
      )

      run = start!(nurse)

      outcomes =
        Enum.reduce_while(1..20, [], fn _, acc ->
          case step(run) do
            {:ok, :queued} -> {:cont, [:queued | acc]}
            other -> {:halt, [other | acc]}
          end
        end)

      assert length(outcomes) <= 7
      assert %{status: status} = Domain.get_run!(run.id)
      assert status != :queued
      assert invocations(run) == []
    end

    test "the keys a refusal names are few and short, however many or long the call sent" do
      stray = for n <- 1..50, into: %{}, do: {String.duplicate("k", 5_000) <> "#{n}", n}

      assert {:error, [message]} = Toolset.normalize(tool(), stray)
      assert byte_size(message) < 600

      assert byte_size(Toolset.refusal([message])) < 1_500
      assert message =~ "more"
    end

    test "a NUL in flat arguments is refused at request time, and the run goes on",
         %{nurse: nurse} do
      flat = %{good_input() | "licence_number" => "RN-" <> <<0>> <> "1"}

      ScriptedModel.script!([
        {:tools, [{"call_nul", @record, flat}]},
        {:text, ~s({"recorded": 0})}
      ])

      run = start!(nurse)
      assert {:ok, :waiting} = step(run)

      assert [row] = invocations(run)
      assert {row.status, row.failure_class} == {:rejected, :rejected}
      assert row.args["licence_number"] == "RN-\\u00001"
      assert {:ok, :completed} = step(run)
    end

    test "a NUL in a flat key is named visibly and cannot reach a record" do
      assert {:error, [message]} = Toolset.normalize(tool(), %{("k" <> <<0>>) => 1})
      refute message =~ <<0>>
    end
  end

  describe "text the model sent that is not an object, as a provider streams it" do
    # A loop hands a call over with its arguments already decoded, and the decoding is
    # forgiving (it closes what was cut off, reads what it cannot repair as no arguments).
    # None of that is what the model sent: such a call is answered, never requested.
    for {label, text} <- [
          garbage: "{not json",
          cut_off: ~s({"input": {"licence_number": "RN-1", "clinician_name": "SYNTHETIC Dana),
          trailing_comma:
            ~s({"input": {"licence_number": "RN-1", "clinician_name": "SYNTHETIC Dana Reyes",}}),
          code_fence:
            "```json\n" <>
              ~s({"input": {"licence_number": "RN-1", "clinician_name": "X"}}) <> "\n```",
          list: ~s([{"licence_number": "RN-1"}])
        ] do
      @text text

      test "#{label} is answered, and nothing is requested or run", %{nurse: nurse} do
        ScriptedModel.script!([
          {:streamed_tools, [{"call_text", @record, @text}]},
          {:text, ~s({"recorded": 0})}
        ])

        run = start!(nurse)
        capture_log(fn -> assert {:ok, :queued} = step(run) end)

        assert invocations(run) == []
        assert Ash.read!(CredentialCheck, authorize?: false) == []
        assert {:ok, :completed} = step(run)

        [_first, second] = ScriptedModel.requests()

        assert %{"error" => "not run: rejected", "errors" => [%{"message" => message}]} =
                 refusal(second, "call_text")

        assert message =~ "JSON"
        refute message =~ "RN-1"
      end
    end

    test "text that parses as an object is read as sent", %{nurse: nurse} do
      text = Jason.encode!(%{"input" => good_input()})

      ScriptedModel.script!([
        {:streamed_tools, [{"call_text", @record, text}]},
        {:text, ~s({"recorded": 0})}
      ])

      run = start!(nurse)
      assert {:ok, :waiting} = step(run)
      assert [%{args: args}] = invocations(run)
      assert args == good_input()
    end

    test "a call found after a step is read from what was sent too", %{nurse: nurse} do
      ScriptedModel.script!([{:text, ~s({"recorded": 0})}])
      run = start!(nurse)

      cut_off = ~s({"input": {"licence_number": "RN-1", "clinician_name": "SYNTHETIC Dana)
      journal_calls!(run, [{"call_cut", cut_off}])

      assert {:ok, :completed} = step(run)
      assert invocations(run) == []
    end

    test "a provider's mark that the arguments were lost survives the journal" do
      call =
        ReqLLM.ToolCall.new("c1", @record, "{}")
        |> ReqLLM.ToolCall.put_metadata(%{error: {:args_lost, :json_decode_error}})

      message = ReqLLM.Context.assistant("", tool_calls: [call])
      assert %{"c1" => :lost} = Toolset.sent([message])

      replayed =
        [message]
        |> AshAi.Transcript.to_parts()
        |> AshAi.Transcript.from_parts()
        |> Enum.filter(&(&1.role == :assistant))

      assert %{"c1" => :lost} = Toolset.sent(replayed)

      plain = ReqLLM.Context.assistant("", tool_calls: [ReqLLM.ToolCall.new("c2", @record, "{}")])
      assert %{"c2" => "{}"} = Toolset.sent([plain])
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
