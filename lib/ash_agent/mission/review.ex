# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Review do
  @moduledoc """
  A person's review of one criterion of a mission: the rules for accepting and waiving it,
  when a review lapses, and what a criterion counts as once reviewed. Pure functions over
  data the host holds; the host owns the rows (`AshAgent.Mission.CriterionReview`), the
  people, who may review at all, and what each criterion's outcome is.

  ## The outcome a review is made on

  The host says what is known of a criterion, as a string:

  | Outcome | Means |
  |---|---|
  | `"met"` | a current verdict says it holds |
  | `"not_met"` | a current verdict says it does not |
  | `"review"` | the check proposes, and a person decides |
  | `"stale"` | its verdict was taken over other criteria, or on an answer the run went on from |
  | `"unknown"` | nothing settled it: no run, no verdict, a check that did not settle, or evidence the reviewer may not see |
  | `"retired"` | it no longer counts |

  `"stale"` is a kind of unknown here: nothing current says the criterion holds.

  ## The rules (`check/4`)

    * **Who.** A person (a `:person` principal, `AshAgent.ExecutionIdentity`) reviews,
      never an automation, and never the person who approved the mission: the one who bound
      the goal does not also say it was reached. The mission must be approved.
    * **Accept** is allowed only on `"met"` and `"review"`. An accepted `"review"` counts as
      met: a person decided what the check left to a person. Accept is refused on
      `"unknown"` and `"stale"` (nothing says it holds), on `"not_met"` (a verdict says it
      does not) and on `"retired"`.
    * **Waive** is allowed only on `"unknown"` and `"stale"`, and only with a written
      reason. `"not_met"` can never be waived. `"review"` is decided by accepting it, not
      waived, and `"met"` has nothing to waive.
    * **Once.** A criterion has at most one review that has not lapsed.

  These match `AshAcceptance.Certification`'s waivers: a waiver covers what is not known,
  never what failed.

  ## A review lapses (`lapsed?/3`)

  A review binds what it was made on (`binding/3`): the mission's `criteria_lock`, the
  criterion's `"version"`, and the run whose verdict the outcome came from. It lapses when
  the lock or the version changes, or when a later run is judged. A lapsed review is out of
  date: it is shown as such and never counted.

  ## What a criterion counts as (`counts_as/2`)

  With a review that has not lapsed, an accepted criterion counts as `"met"` and a waived
  one as `"waived"`. A waived criterion is never met. Without one, or with a lapsed one, the
  criterion counts as its outcome.
  """

  @decisions ~w(accept waive)
  @outcomes ~w(met not_met review stale unknown retired)
  @acceptable ~w(met review)
  @waivable ~w(stale unknown)

  @doc "The decisions a person may make on a criterion."
  @spec decisions() :: [String.t()]
  def decisions, do: @decisions

  @doc "The outcomes a host can give a criterion."
  @spec outcomes() :: [String.t()]
  def outcomes, do: @outcomes

  @doc "Whether a criterion with `outcome` can be accepted."
  @spec acceptable?(String.t()) :: boolean()
  def acceptable?(outcome), do: outcome in @acceptable

  @doc "Whether a criterion with `outcome` can be waived."
  @spec waivable?(String.t()) :: boolean()
  def waivable?(outcome), do: outcome in @waivable

  @doc """
  Checks a review before the host stores it. `review` is
  `%{"criterion", "decision", "reason", "by"}`, where `"by"` is the reviewer's principal
  (string keys); `mission` has `status`, `approved_by` and `criteria`; `outcome` is the
  criterion's outcome. `opts`: `reviews`, the criterion's reviews already stored, as
  `binding/3` stamped them, and `run_id`, the run whose verdict the outcome came from.
  Returns `:ok` or `{:refused, reason}`.
  """
  @spec check(map(), map(), String.t(), keyword()) :: :ok | {:refused, String.t()}
  def check(review, mission, outcome, opts \\ []) do
    criterion = review["criterion"]
    decision = review["decision"]

    cond do
      not person?(review["by"]) ->
        {:refused, "only a person may review a criterion"}

      status(mission) != :approved ->
        {:refused, "the mission is not approved, so it has nothing to review"}

      approver?(review["by"], mission) ->
        {:refused, "the person who approved the mission may not review its criteria"}

      is_nil(criterion(mission, criterion)) ->
        {:refused, "#{inspect(criterion)} is not a criterion of this mission"}

      decision not in @decisions ->
        {:refused, "a review accepts or waives a criterion"}

      outcome not in @outcomes ->
        {:refused, "what is known of #{criterion} could not be read"}

      decision == "accept" ->
        accept(criterion, outcome, opts, review, mission)

      true ->
        waive(criterion, outcome, opts, review, mission)
    end
  end

  defp accept(criterion, outcome, opts, review, mission) do
    case outcome do
      ok when ok in @acceptable -> once(criterion, opts, review, mission)
      "not_met" -> {:refused, "#{criterion} is not met: it cannot be accepted"}
      "retired" -> {:refused, "#{criterion} is retired: it no longer counts"}
      _unknown -> {:refused, "#{criterion} is not known: it can only be waived, not accepted"}
    end
  end

  defp waive(criterion, outcome, opts, review, mission) do
    cond do
      outcome == "not_met" ->
        {:refused, "#{criterion} is not met: a waiver cannot be applied to not met"}

      outcome == "met" ->
        {:refused, "#{criterion} is met: there is nothing to waive"}

      outcome == "review" ->
        {:refused, "#{criterion} waits for a person to decide: accept it instead of waiving it"}

      outcome == "retired" ->
        {:refused, "#{criterion} is retired: it no longer counts"}

      not written?(review["reason"]) ->
        {:refused, "a waiver needs a written reason"}

      true ->
        once(criterion, opts, review, mission)
    end
  end

  defp once(criterion, opts, _review, mission) do
    run_id = Keyword.get(opts, :run_id)

    if Enum.any?(Keyword.get(opts, :reviews, []), &(not lapsed?(&1, mission, run_id))),
      do: {:refused, "#{criterion} is already reviewed"},
      else: :ok
  end

  @doc """
  What a review is made on, to store with it: the mission's `criteria_lock`, the
  criterion's `"version"`, the `run_id` whose verdict the outcome came from (nil when no run
  was judged), and the `outcome` itself.
  """
  @spec binding(map(), String.t(), keyword()) :: map()
  def binding(mission, criterion, opts) do
    %{
      "criteria_lock" => field(mission, :criteria_lock),
      "criterion_version" => version(criterion(mission, criterion)),
      "run_id" => Keyword.get(opts, :run_id),
      "outcome" => Keyword.fetch!(opts, :outcome)
    }
  end

  @doc """
  Whether `review` (with what `binding/3` stamped, string or atom keys) has lapsed: the
  mission's `criteria_lock` or the criterion's version changed, or `run_id`, the run judged
  now, is a later one than the review was made on. While no run is judged (`run_id` nil) a
  review made on a run stands.
  """
  @spec lapsed?(map(), map(), String.t() | nil) :: boolean()
  def lapsed?(review, mission, run_id) do
    criterion = criterion(mission, field(review, :criterion))

    cond do
      field(review, :criteria_lock) != field(mission, :criteria_lock) -> true
      is_nil(criterion) -> true
      field(review, :criterion_version) != version(criterion) -> true
      is_nil(run_id) -> false
      true -> field(review, :run_id) != run_id
    end
  end

  @doc """
  What a criterion with `outcome` counts as, given its review that has not lapsed (or nil):
  `"met"` when accepted, `"waived"` when waived, else the outcome.
  """
  @spec counts_as(String.t(), map() | nil) :: String.t()
  def counts_as(outcome, nil), do: outcome

  def counts_as(outcome, review) do
    case to_string(field(review, :decision)) do
      "accept" -> if outcome in @acceptable, do: "met", else: outcome
      "waive" -> if outcome in @waivable, do: "waived", else: outcome
      _other -> outcome
    end
  end

  defp person?(%{"type" => type, "id" => id}) when type in ["person", :person],
    do: is_binary(id) and id != ""

  defp person?(_other), do: false

  defp approver?(%{"id" => id}, mission) do
    case field(mission, :approved_by) do
      %{"id" => ^id} -> true
      %{id: ^id} -> true
      _other -> false
    end
  end

  defp status(mission), do: mission |> field(:status) |> to_status()

  defp to_status(status) when is_atom(status), do: status
  defp to_status("approved"), do: :approved
  defp to_status(_other), do: :other

  defp criterion(mission, id) do
    mission
    |> field(:criteria)
    |> List.wrap()
    |> Enum.find(&(is_map(&1) and to_string(&1["id"] || &1[:id]) == to_string(id)))
  end

  defp version(nil), do: nil
  defp version(criterion), do: criterion["version"] || criterion[:version]

  defp field(map, key) when is_map(map),
    do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp written?(text), do: is_binary(text) and String.trim(text) != ""
end
