# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.DoneCondition do
  @moduledoc """
  Decides whether a run under a mission is done. It runs on the run's final answer, after
  the answer casts to the version's `output_type` and before the run completes, and its
  verdict routes the run (`AshAgent.Run.Stepper`):

  | Verdict (`AshAgent.Mission.Verdict.fold/1`) | Route |
  |---|---|
  | `met` (or `attested`) | the run completes with its answer |
  | `not_met` | a repair turn naming each failed criterion and its reasons, within the version's `max_repairs`; past that the run fails as `:rejected` with `"criteria_not_met"` |
  | `insufficient`, `review`, or anything else | the run waits on a person (`blocked_on: :review`) with its answer held, until the host's `decide` |

  A done-condition that raises, exits or throws, in `check/4` or in the callbacks asked before
  it, gives an `insufficient` verdict.

  The verdict is recorded on the run in the same write that moves it, with the done-condition
  that decided (`AshAgent.Mission.Verdict`). A run with no
  mission never reaches a done-condition: its answer completes it, as before. A run whose
  mission's approval no longer holds, or whose criteria lock is not the mission's, is not
  checked: its verdict is `insufficient` and a person decides. The run a done-condition is
  given has the model call that gave the answer counted (`step_count`, `tool_call_count`
  and the token counters).

  ## Implementing one

  The host names its module in the run resource's `run` section (`done_condition`); the
  default is `AshAgent.Mission.DoneCondition.Default`. A mission may name its own in its
  `done_condition`, one of those the host lists in the mission resource's `done_conditions`
  (`AshAgent.Mission.NamedCondition`), which decides its runs instead. `use AshAgent.Mission.DoneCondition`
  gives a module the staged check below with overridable defaults, so a host overrides only
  the stage it has something for:

      defmodule MyApp.Missions.DoneCondition do
        use AshAgent.Mission.DoneCondition

        @impl true
        def evidence_opts(run, _mission, _opts),
          do: [checks: MyApp.Missions.checks_of(run), changes: MyApp.Missions.changes_of(run)]

        @impl true
        def self_check_prompt(_run, _mission),
          do: "Before you finish: re-read the criteria and check your work against each."
      end

  ## The stages

  `check/4` of a module that `use`s this one evaluates the mission's criteria in order, and
  a later stage runs only when the earlier ones found nothing `not_met`, so a failed check
  costs no judge call:

    1. **Observed** (deterministic): every criterion with an `"observe"` list is checked
       over the run's evidence (`evidence/4`) by the evaluator (`evaluator/0`), a module
       with `verdict(criterion, [evidence]) :: %{"verdict" => ..., "reasons" => [...]}`.
       The default evaluator is `AshAcceptance.AgentRun.Criterion` when that module is
       loaded, reached by name at run time: this package does not depend on it. With no
       evaluator, each such criterion is `insufficient`.
    2. **Journeys** (`journeys/4`): the host reruns the journeys the run's change touches
       and returns their verdicts as entries. The default runs none.
    3. **Judged**: every criterion without `"observe"` goes to `judge/4`. The default
       returns `insufficient`: with no judge, a person decides.

  A stage that raises or returns an error makes the criteria it covers `insufficient`,
  with the reason: a check that could not run never passes.

  An evaluator's `verdict/2` and a judge's `judge/4` return an entry map, or
  `{:ok, entry}` / `{:error, reason}` (the shape `AshAcceptance.AgentRun.Judged.verdict/4`
  returns, so a host's `judge/4` may return it as is). `{:error, reason}` is
  `insufficient` with the reason.
  """

  alias AshAgent.Mission.Verdict

  @typedoc "A run's verdict, as `AshAgent.Mission.Verdict` describes it."
  @type verdict :: %{String.t() => term()}

  @doc """
  The verdict of the run's final answer: `output` is the answer as cast
  (`%{"value" => value}`). `opts` carry the machinery's `actor` and `tenant`.
  """
  @callback check(
              run :: Ash.Resource.record(),
              mission :: Ash.Resource.record(),
              output :: map(),
              opts :: keyword()
            ) :: {:ok, verdict()} | {:error, term()}

  @doc """
  The prompt of one self-check turn the run is given on its first final answer, before the
  done-condition runs, or `nil` for none. The text is the host's.
  """
  @callback self_check_prompt(run :: Ash.Resource.record(), mission :: Ash.Resource.record()) ::
              String.t() | nil

  @doc "The run's evidence for observed criteria (default: `AshAcceptance.AgentRun.Records`)."
  @callback evidence(
              run :: Ash.Resource.record(),
              mission :: Ash.Resource.record(),
              output :: map(),
              opts :: keyword()
            ) :: {:ok, term()} | {:error, term()}

  @doc """
  What the host adds to the default evidence: `checks`, `changes`, `tree`, `records`,
  `refs`, as `AshAcceptance.AgentRun` names them. Default `[]`.
  """
  @callback evidence_opts(
              run :: Ash.Resource.record(),
              mission :: Ash.Resource.record(),
              opts :: keyword()
            ) :: keyword()

  @doc "The module that decides an observed criterion over evidence, or `nil` for none."
  @callback evaluator() :: module() | nil

  @doc """
  Verdict entries for the journeys the run's change touches, given the observed entries.
  Default: `{:ok, []}`.
  """
  @callback journeys(
              run :: Ash.Resource.record(),
              mission :: Ash.Resource.record(),
              observed :: [Verdict.entry()],
              opts :: keyword()
            ) :: {:ok, [Verdict.entry()]} | {:error, term()}

  @doc """
  The verdict entry of a judged criterion. Default: `insufficient`.

  `opts` carry, besides the machinery's `actor` and `tenant`: `output`, the final
  answer as cast (`%{"value" => value}`), and `evidence`, the run's evidence as
  `evidence/4` returned it (`{:ok, evidence}` or `{:error, reason}`). The evidence is
  gathered once per check and shared by the observed and judged stages, so a judge
  never re-runs the host's checks.
  """
  @callback judge(
              criterion :: map(),
              run :: Ash.Resource.record(),
              mission :: Ash.Resource.record(),
              opts :: keyword()
            ) :: Verdict.entry() | {:ok, Verdict.entry()} | {:error, term()}

  @doc """
  How long, in milliseconds, the done-condition may take: before it runs, the run's lease
  is renewed for this long from now, so a slow check is not taken over by `recover`.
  Default `default_lease_for/0`, the claim's default lease.
  """
  @callback lease_for(run :: Ash.Resource.record(), mission :: Ash.Resource.record()) ::
              non_neg_integer()

  @optional_callbacks self_check_prompt: 2,
                      lease_for: 2,
                      evidence: 4,
                      evidence_opts: 3,
                      evaluator: 0,
                      journeys: 4,
                      judge: 4

  defmacro __using__(_opts) do
    quote do
      @behaviour AshAgent.Mission.DoneCondition

      @impl true
      def check(run, mission, output, opts),
        do: AshAgent.Mission.DoneCondition.staged(__MODULE__, run, mission, output, opts)

      @impl true
      def self_check_prompt(_run, _mission), do: nil

      @impl true
      def lease_for(_run, _mission), do: AshAgent.Mission.DoneCondition.default_lease_for()

      @impl true
      def evidence(run, mission, output, opts),
        do:
          AshAgent.Mission.DoneCondition.Evidence.default(__MODULE__, run, mission, output, opts)

      @impl true
      def evidence_opts(_run, _mission, _opts), do: []

      @impl true
      def evaluator, do: AshAgent.Mission.DoneCondition.default_evaluator()

      @impl true
      def journeys(_run, _mission, _observed, _opts), do: {:ok, []}

      @impl true
      def judge(criterion, _run, _mission, _opts),
        do: AshAgent.Mission.DoneCondition.unjudged(criterion)

      defoverridable check: 4,
                     self_check_prompt: 2,
                     lease_for: 2,
                     evidence: 4,
                     evidence_opts: 3,
                     evaluator: 0,
                     journeys: 4,
                     judge: 4
    end
  end

  @default_evaluator AshAcceptance.AgentRun.Criterion

  @doc "The done-condition's lease when it names none: 300 000 ms, the claim's default."
  @spec default_lease_for() :: non_neg_integer()
  def default_lease_for, do: 300_000

  @doc """
  `AshAcceptance.AgentRun.Criterion` when it is loaded, else `nil`. Reached by name at run
  time: this package does not depend on it.
  """
  @spec default_evaluator() :: module() | nil
  def default_evaluator do
    if Code.ensure_loaded?(@default_evaluator), do: @default_evaluator
  end

  @doc "The entry of a judged criterion when there is no judge: `insufficient`."
  @spec unjudged(map()) :: Verdict.entry()
  def unjudged(criterion) do
    entry(criterion, "judged", %{
      "verdict" => "insufficient",
      "reasons" => ["no judge is configured: a person decides"]
    })
  end

  @doc "The staged check of `module` (see the moduledoc). `use` calls it from `check/4`."
  @spec staged(module(), Ash.Resource.record(), Ash.Resource.record(), map(), keyword()) ::
          {:ok, verdict()}
  def staged(module, run, mission, output, opts) do
    criteria = Enum.map(mission.criteria || [], &stringify/1)
    {observed, judged} = Enum.split_with(criteria, &is_list(&1["observe"]))
    evaluator = if observed != [], do: module.evaluator()

    # Gathered once, and only when a stage reads it: the observed stage with an
    # evaluator, or the judged stage.
    evidence =
      if (observed != [] and evaluator != nil) or judged != [],
        do: evidence(module, run, mission, output, opts)

    judge_opts = Keyword.merge(opts, output: output, evidence: evidence)

    entries =
      observed
      |> observe(evaluator, evidence)
      |> then_if_clear(fn entries -> entries ++ journeys(module, run, mission, entries, opts) end)
      |> then_if_clear(fn entries ->
        entries ++ Enum.map(judged, &judge(module, &1, run, mission, judge_opts))
      end)

    {:ok,
     %{
       "verdict" => Verdict.fold(entries),
       "criteria_lock" => mission.criteria_lock,
       "criteria" => entries
     }}
  end

  defp then_if_clear(entries, next),
    do: if(Verdict.failed(entries) == [], do: next.(entries), else: entries)

  defp observe([], _evaluator, _evidence), do: []

  defp observe(criteria, nil, _evidence),
    do: insufficient(criteria, "observed", "no evaluator for observed criteria is loaded")

  defp observe(criteria, evaluator, {:ok, evidence}) do
    Enum.map(criteria, fn criterion ->
      guarded(criterion, "observed", fn -> evaluator.verdict(criterion, [evidence]) end)
    end)
  end

  defp observe(criteria, _evaluator, {:error, reason}),
    do: insufficient(criteria, "observed", "no evidence: #{describe(reason)}")

  defp evidence(module, run, mission, output, opts) do
    case module.evidence(run, mission, output, opts) do
      {:ok, evidence} -> {:ok, evidence}
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp journeys(module, run, mission, entries, opts) do
    case module.journeys(run, mission, entries, opts) do
      {:ok, extra} when is_list(extra) ->
        Enum.map(extra, fn e -> e |> stringify() |> Map.put_new("stage", "journeys") end)

      {:error, reason} ->
        [
          %{
            "id" => "journeys",
            "stage" => "journeys",
            "verdict" => "insufficient",
            "reasons" => ["the journeys could not be run: #{describe(reason)}"]
          }
        ]
    end
  rescue
    error ->
      [
        %{
          "id" => "journeys",
          "stage" => "journeys",
          "verdict" => "insufficient",
          "reasons" => ["the journeys could not be run: #{Exception.message(error)}"]
        }
      ]
  end

  defp judge(module, criterion, run, mission, opts),
    do: guarded(criterion, "judged", fn -> module.judge(criterion, run, mission, opts) end)

  # One criterion's entry from what a stage returned; what raised or is not a verdict is
  # `insufficient`.
  defp guarded(criterion, stage, fun) do
    case fun.() do
      %{} = result ->
        entry(criterion, stage, stringify(result))

      {:ok, %{} = result} ->
        entry(criterion, stage, stringify(result))

      {:error, reason} ->
        entry(criterion, stage, %{
          "verdict" => "insufficient",
          "reasons" => ["the check could not run: #{describe(reason)}"]
        })

      other ->
        entry(criterion, stage, %{"verdict" => "insufficient", "reasons" => [describe(other)]})
    end
  rescue
    error ->
      entry(criterion, stage, %{
        "verdict" => "insufficient",
        "reasons" => ["the check raised: #{Exception.message(error)}"]
      })
  end

  defp insufficient(criteria, stage, reason),
    do:
      Enum.map(
        criteria,
        &entry(&1, stage, %{"verdict" => "insufficient", "reasons" => [reason]})
      )

  defp entry(criterion, stage, result) do
    %{
      "id" => criterion["id"],
      "version" => criterion["version"],
      "stage" => stage,
      "verdict" => Verdict.normal(result["verdict"]),
      "reasons" => Enum.map(List.wrap(result["reasons"]), &to_string/1)
    }
    |> keep(result)
  end

  # What a judge rested on travels with its entry (the cited atom ids, the results it
  # was decided from, a ledger reference when the judge names one), so the run's
  # verdict can be followed to the judge's record.
  @entry_extras ["cited", "judged", "ledger"]

  defp keep(entry, result) do
    Enum.reduce(@entry_extras, entry, fn key, acc ->
      case result[key] do
        nil -> acc
        [] -> acc
        value -> Map.put(acc, key, value)
      end
    end)
  end

  defp stringify(%{} = map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)

  defp describe(reason) when is_binary(reason), do: reason
  defp describe(%{__exception__: true} = error), do: Exception.message(error)
  defp describe(reason), do: inspect(reason)
end
