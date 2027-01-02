# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Verdict do
  @moduledoc """
  A mission's verdict: one per criterion, folded into one for the run. The vocabulary is
  the acceptance verdict lattice's (`met`, `not_met`, `insufficient`, `review`, `attested`,
  `unreachable`, `retired`), as strings, so a host that keeps its criteria in an
  acceptance package records the same values it gates on.

  `fold/1` orders `not_met` over `insufficient` over `review` over `met`. `attested` counts
  as `met`; a `retired` criterion no longer counts; `unreachable`, and any value outside
  the vocabulary, is `insufficient`. A verdict over no criteria is `insufficient`. Unknown
  never passes.

  A run's verdict, as `AshAgent.Run` records it in `verdict`:

      %{
        "verdict" => "not_met",
        "criteria_lock" => "…",
        "criteria" => [
          %{"id" => "AC-1", "version" => 1, "verdict" => "not_met", "stage" => "observed",
            "reasons" => ["…"]}
        ]
      }

  The package adds `"done_condition"`, which done-condition decided:
  `%{"name" => "MyClinic.Missions.Audit", "from" => "mission"}`, where `from` is `"mission"` when
  the mission named it and `"run"` when it is the run resource's. A name that could not be
  resolved is recorded too, beside the `insufficient` verdict it led to. It is absent when the
  run's mission could not be read, and on verdicts recorded before it existed.

  ## An entry

  | Key | What |
  |---|---|
  | `id`, `version` | the criterion |
  | `verdict` | one of the vocabulary |
  | `stage` | `observed`, `journeys` or `judged`: what decided it |
  | `reasons` | why, as text |
  | `cited` | what the judge said it cites: a list of evidence atom ids |
  | `judged` | the results the judge said it decided from |
  | `ledger` | the judge's reference to its own record |
  | `cut` | what was left out of the three above to keep the entry small |

  `cited`, `judged` and `ledger` are **the judge's own account**. Nothing here checks that a
  cited atom exists, that the results led to the verdict or that the ledger holds the
  record, and none of them is read to decide the run.

  Each is there only when the evaluator or judge returned it. A `cited` that is absent was
  not recorded; `"cited" => []` says the judge cited nothing.

  Each holds at most 32,768 bytes of JSON. A list keeps its first items while they fit, and
  an item is never shortened. `cut` then has the field's name with how many of its items
  were kept: `%{"judged" => %{"kept" => 2, "of" => 9}}`. When not even the first fits
  the field is absent and `cut` says `"kept" => 0`, so read `cut` before taking an absent
  field as not recorded. A cut changes no verdict.

  They are stored as JSON: a tuple, say, is its `inspect/1`, and a struct without a usable
  JSON form is stored as its type name (`AshAgent.Storable.data/1`). An item nested about 90
  levels deep or more, or with a number of more than 1,000 digits, is left out like one that
  does not fit.

  `reasons` are made text the same way, so a reason of another type does not change the
  verdict. When a stage raised, the reason names the exception's type and never its message,
  which may quote what the check was reading.

  ## The verdict event

  Every time a run under a mission is moved on a verdict, `[:ash_agent, :mission, :verdict]`
  (`event/0`) is emitted with `:telemetry.execute/3`, after the write that records it, so
  a host can route or report on the verdict and not just the run's status. Measurements:
  `system_time`. Metadata is identifiers and the verdict only: never the run itself, its
  input or output, a tool call's arguments or a criterion's evidence, so a handler that
  logs or forwards the event leaks none of them (read the run by its id for those).
  A handler that raises is isolated by `:telemetry`: the run is not affected. Metadata:

    * `run_id` and `mission_id`: the run and its mission;
    * `verdict`: the run's verdict (`met`, `not_met`, `insufficient` or `review`; a verdict
      that is none of these is `insufficient`, never `met`);
    * `outcome`: the status the write moved the run to (`:completed`, `:queued` for a repair
      turn, `:failed`, or `:waiting` on a person);
    * `source`: `:done_condition` when the done-condition decided, `:decision` when a person
      decided a run waiting on review (`decide`). The decision is in the run's verdict, as
      `"decision"`;
    * `done_condition` and `done_condition_from`: the name of the done-condition that gave the
      verdict, and `"mission"` or `"run"` for where it was named, as the run's verdict records
      them. `nil` when it records none.

  A write that is refused (a lease lost, a decision that no longer applies) emits nothing.
  """

  alias AshAgent.Storable

  @event [:ash_agent, :mission, :verdict]

  @verdicts ~w(met not_met insufficient review attested unreachable retired)
  @passing ~w(met attested)

  @typedoc "One criterion's verdict."
  @type entry :: %{String.t() => term()}

  @doc "The telemetry event a verdict is emitted as (see the moduledoc)."
  @spec event() :: [atom()]
  def event, do: @event

  @doc """
  Emits the verdict event for `run`, just recorded under a verdict, from `source`
  (`:done_condition` or `:decision`). `verdict` is what was recorded, for a caller whose host
  seals the run's; without it the run's own is read.
  """
  @spec emit(struct(), :done_condition | :decision, map() | nil) :: :ok
  def emit(run, source, verdict \\ nil) when source in [:done_condition, :decision] do
    verdict = verdict || run.verdict
    condition = recorded_condition(verdict)

    :telemetry.execute(@event, %{system_time: System.system_time()}, %{
      run_id: run.id,
      mission_id: run.mission_id,
      verdict: normal(recorded_verdict(verdict)),
      outcome: run.status,
      source: source,
      done_condition: condition["name"],
      done_condition_from: condition["from"]
    })
  end

  defp recorded_verdict(%{"verdict" => verdict}), do: verdict
  defp recorded_verdict(_none), do: nil

  defp recorded_condition(%{"done_condition" => %{} = condition}), do: condition
  defp recorded_condition(_none), do: %{}

  @doc "Every verdict of the vocabulary."
  @spec verdicts() :: [String.t()]
  def verdicts, do: @verdicts

  @doc "Whether `verdict` lets a run's answer stand: `met` or `attested`."
  @spec passing?(String.t()) :: boolean()
  def passing?(verdict), do: verdict in @passing

  @doc "The run's verdict over `entries` (see the moduledoc)."
  @spec fold([entry()]) :: String.t()
  def fold(entries) do
    verdicts =
      entries
      |> Enum.map(&normal(&1["verdict"]))
      |> Enum.reject(&(&1 == "retired"))

    cond do
      verdicts == [] -> "insufficient"
      "not_met" in verdicts -> "not_met"
      "insufficient" in verdicts -> "insufficient"
      "review" in verdicts -> "review"
      true -> "met"
    end
  end

  @doc """
  `verdict` as one of the vocabulary's values, read as `insufficient` when it is not one
  (unknown never passes), and `unreachable` read as `insufficient` too: it is never met.
  """
  @spec normal(term()) :: String.t()
  def normal(verdict) when verdict in ["met", "attested"], do: "met"
  def normal(verdict) when verdict in ["not_met", "review", "retired"], do: verdict

  def normal(verdict) when is_atom(verdict) and not is_nil(verdict),
    do: normal(Atom.to_string(verdict))

  def normal(_other), do: "insufficient"

  @doc "The entries of `entries` whose verdict is `not_met`."
  @spec failed([entry()]) :: [entry()]
  def failed(entries), do: Enum.filter(entries, &(normal(&1["verdict"]) == "not_met"))

  @doc """
  The repair turn a run gets when its verdict is `not_met`: each failed criterion by id,
  with its reasons.
  """
  @spec repair_prompt(map()) :: String.t()
  def repair_prompt(verdict) do
    lines =
      for entry <- verdict["criteria"] |> List.wrap() |> Enum.filter(&is_map/1) |> failed() do
        reasons = entry["reasons"] |> List.wrap() |> Enum.map_join("; ", &Storable.text/1)
        "- #{Storable.text(entry["id"])}: #{if reasons == "", do: "not met", else: reasons}"
      end

    Enum.join(
      ["Your answer does not yet meet these acceptance criteria:" | lines] ++
        ["Fix what they name, then answer again."],
      "\n"
    )
  end
end
