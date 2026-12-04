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
  """

  @verdicts ~w(met not_met insufficient review attested unreachable retired)
  @passing ~w(met attested)

  @typedoc "One criterion's verdict."
  @type entry :: %{String.t() => term()}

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
      for entry <- failed(verdict["criteria"] || []) do
        reasons = Enum.join(List.wrap(entry["reasons"]), "; ")
        "- #{entry["id"]}: #{if reasons == "", do: "not met", else: reasons}"
      end

    Enum.join(
      ["Your answer does not yet meet these acceptance criteria:" | lines] ++
        ["Fix what they name, then answer again."],
      "\n"
    )
  end
end
