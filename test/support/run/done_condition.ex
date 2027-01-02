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
  @moduledoc """
  A done-condition the host lists that a test makes lose the behaviour after the host compiled
  (`lose_behaviour!/0`), as a later release of a host's module may.
  """

  use AshAgent.Mission.DoneCondition

  @doc "Loads this module with a `check/4` that always passes and without the behaviour."
  def lose_behaviour! do
    pass = {:tuple, 1, [{:atom, 1, :ok}, :erl_parse.abstract(%{"verdict" => "met"})]}
    args = List.duplicate({:var, 1, :_}, 4)

    {:ok, module, binary} =
      :compile.forms([
        {:attribute, 1, :module, __MODULE__},
        {:attribute, 1, :export, [check: 4]},
        {:function, 1, :check, 4, [{:clause, 1, args, [], [pass]}]}
      ])

    :code.purge(module)
    {:module, ^module} = :code.load_binary(module, ~c"nofile", binary)
    :ok
  end
end

defmodule AshAgent.Test.HungEvaluator do
  @moduledoc "An evaluator whose call times out."

  def verdict(_criterion, _evidence), do: exit({:timeout, "SYNTHETIC-OUTPUT"})
end

defmodule AshAgent.Test.MissionDoneCondition do
  @moduledoc """
  A mission's own done-condition for the tests: the same stages as
  `AshAgent.Test.DoneCondition`, with a self-check prompt a test can tell apart from
  the run resource's.
  """

  use AshAgent.Mission.DoneCondition

  # Needs the mission resource when it compiles, and the mission resource lists it: a host's
  # may too, so the list must not make the resource need it back.
  @impl true
  def self_check_prompt(_run, %AshAgent.Test.Mission{}),
    do: "SYNTHETIC: the mission's own self check."

  @impl true
  def evaluator, do: AshAgent.Test.DoneCondition.Evaluator

  @impl true
  def evidence(run, _mission, output, _opts),
    do: {:ok, %{run_id: run.id, answer: (output || %{})["value"]}}
end
