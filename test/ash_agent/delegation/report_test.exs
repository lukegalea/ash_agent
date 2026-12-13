# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Delegation.ReportTest do
  @moduledoc "What reads as a child's report, and what does not."

  use ExUnit.Case, async: true

  alias AshAgent.Delegation.Report

  doctest Report

  @handles ["step:2", "step:4"]

  defp read(report) when is_map(report), do: report |> Jason.encode!() |> read()
  defp read(text), do: Report.read(text, @handles, "run-1")

  test "a whole report, with its handles made whole" do
    assert {:ok, %{"value" => report}} =
             read(%{
               "summary" => "SYNTHETIC",
               "claims" => [%{"text" => "one lapsed", "handles" => ["step:2", "step:4"]}],
               "artifacts" => [%{"name" => "list", "handle" => "step:4"}],
               "checks" => [%{"name" => "counted twice", "passed" => true}]
             })

    assert [%{"text" => "one lapsed", "handles" => ["run:run-1:step:2", "run:run-1:step:4"]}] =
             report["claims"]

    assert [%{"handle" => "run:run-1:step:4"}] = report["artifacts"]
    assert [%{"passed" => true}] = report["checks"]
  end

  test "anything else does not read" do
    claim = &%{"summary" => "s", "claims" => &1}

    for {bad, why} <- [
          {"", "nothing"},
          {"All done!", "prose"},
          {"null", "null"},
          {"[]", "a list"},
          {"{\"summary\": \"cut o", "cut off"},
          {%{}, "no summary"},
          {%{"summary" => nil}, "a null summary"},
          {%{"summary" => "  "}, "an empty summary"},
          {%{"summary" => 3}, "a number"},
          {%{"summary" => "s", "approved" => true}, "a field nobody defined"},
          {%{"summary" => "s", "status" => "succeeded"}, "a status of its own"},
          {claim.("x"), "claims that are not a list"},
          {claim.(["x"]), "a claim that is text"},
          {claim.([%{"text" => "x"}]), "a claim without handles"},
          {claim.([%{"text" => "x", "handles" => []}]), "a claim with no handle"},
          {claim.([%{"text" => "", "handles" => ["step:2"]}]), "a claim that says nothing"},
          {claim.([%{"text" => "x", "handles" => ["step:3"]}]), "a handle it does not have"},
          {claim.([%{"text" => "x", "handles" => [2]}]), "a handle that is a number"},
          {claim.([%{"text" => "x", "handles" => ["step:2"], "sure" => 1}]), "an extra key"},
          {%{"summary" => "s", "artifacts" => [%{"name" => "a", "handle" => "step:9"}]},
           "an artifact it does not have"},
          {%{"summary" => "s", "artifacts" => [%{"name" => "a"}]}, "an artifact without one"},
          {%{"summary" => "s", "checks" => [%{"name" => "c", "passed" => "yes"}]},
           "a check that is not true or false"},
          {%{"summary" => "s", "checks" => %{}}, "checks that are not a list"}
        ] do
      assert {:error, reason} = read(bad), why
      assert is_binary(reason)
    end
  end

  test "a status the package does not know is not a success" do
    ended = %{status: :completed, output: nil, failure_class: nil, error_code: nil}
    assert Report.status(ended) == "succeeded"

    for {run, status} <- [
          {%{ended | status: :cancelled}, "cancelled"},
          {%{ended | status: :failed, failure_class: :budget}, "exhausted"},
          {%{ended | status: :failed, failure_class: :timeout}, "exhausted"},
          {%{ended | status: :failed, failure_class: :permanent}, "failed"},
          {%{ended | status: :failed, failure_class: :rejected, error_code: "output_uncastable"},
           "unreadable"},
          {%{ended | status: :failed, failure_class: :rejected, error_code: "empty_turn"},
           "unreadable"},
          {%{ended | status: :failed}, "failed"}
        ] do
      assert Report.status(run) == status
    end
  end
end
