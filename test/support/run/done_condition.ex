# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.DoneCondition do
  @moduledoc """
  The test host's done-condition: the staged default, with its evaluator, self-check
  prompt, journeys and judge set per test in the application environment
  (`:ash_agent, :test_done_condition`), so a test can say what each stage answers.

  The evaluator is `AshAgent.Test.DoneCondition.Evaluator`: it reads the run's answer
  as its evidence, and an observation `%{"type" => "answer", "expected" => map}` is `met`
  when the answer holds every expected key and value.
  """

  use AshAgent.Mission.DoneCondition

  @impl true
  def check(run, mission, output, opts) do
    case setting(:check) do
      nil -> super(run, mission, output, opts)
      fun -> fun.()
    end
  end

  @impl true
  def self_check_prompt(_run, _mission) do
    case setting(:self_check_prompt) do
      fun when is_function(fun, 0) -> fun.()
      prompt -> prompt
    end
  end

  @impl true
  def lease_for(run, mission) do
    case setting(:lease_for, AshAgent.Mission.DoneCondition.default_lease_for()) do
      fun when is_function(fun, 2) -> fun.(run, mission)
      ms -> ms
    end
  end

  @impl true
  def evaluator, do: setting(:evaluator, AshAgent.Test.DoneCondition.Evaluator)

  @impl true
  def evidence(run, _mission, output, _opts) do
    case setting(:evidence) do
      nil -> {:ok, %{run_id: run.id, answer: (output || %{})["value"]}}
      fun -> fun.(run)
    end
  end

  @impl true
  def journeys(run, mission, observed, _opts) do
    case setting(:journeys) do
      nil -> {:ok, []}
      fun -> fun.(run, mission, observed)
    end
  end

  @impl true
  def judge(criterion, run, mission, opts) do
    case setting(:judge) do
      nil -> AshAgent.Mission.DoneCondition.unjudged(criterion)
      fun -> fun.(criterion, run, mission, opts)
    end
  end

  defp setting(key, default \\ nil),
    do: Keyword.get(Application.get_env(:ash_agent, :test_done_condition, []), key, default)
end

defmodule AshAgent.Test.DoneCondition.Evaluator do
  @moduledoc false

  @doc "The verdict of `criterion` over the answers of `evidence` (see the parent module)."
  def verdict(criterion, evidence) do
    results =
      for %{"type" => "answer", "expected" => expected} <- criterion["observe"],
          %{answer: answer} <- evidence do
        Enum.all?(expected, fn {key, value} -> is_map(answer) and answer[key] == value end)
      end

    cond do
      results == [] -> %{"verdict" => "insufficient", "reasons" => ["nothing observed"]}
      Enum.all?(results) -> %{"verdict" => "met", "reasons" => ["the answer holds it"]}
      true -> %{"verdict" => "not_met", "reasons" => ["the answer does not hold it"]}
    end
  end
end

defmodule AshAgent.Test.FormerDoneCondition do
  @moduledoc "A module the host still lists, with a `check/4`, that no longer has the behaviour."

  def check(_run, _mission, _output, _opts), do: {:ok, %{"verdict" => "met"}}
end

defmodule AshAgent.Test.MissionDoneCondition do
  @moduledoc """
  A mission's own done-condition for the tests: the same stages as
  `AshAgent.Test.DoneCondition`, with a self-check prompt a test can tell apart from
  the run resource's.
  """

  use AshAgent.Mission.DoneCondition

  @impl true
  def self_check_prompt(_run, _mission), do: "SYNTHETIC: the mission's own self check."

  @impl true
  def evaluator, do: AshAgent.Test.DoneCondition.Evaluator

  @impl true
  def evidence(run, _mission, output, _opts),
    do: {:ok, %{run_id: run.id, answer: (output || %{})["value"]}}
end
