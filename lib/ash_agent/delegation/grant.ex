# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Delegation.Grant do
  @moduledoc """
  What a run may give a child of its budget, as arithmetic over the two rows. Pure.

  Four meters are carved: `"prompt_tokens"`, `"output_tokens"`, `"tool_calls"` and
  `"seconds"`. For one meter with a `limit`, of which `used` is spent and `held` is held for
  children still at work (`cap/3`):

    * *unspent* is `limit - used`, and *free* is `unspent - held`;
    * a child gets at most 40% of what is free, rounded down;
    * and never so much that less than 40% of what is unspent, rounded up, stays free: the
      part the run keeps for itself while its children work.

  Both roundings favour the run that delegates, so a meter with fewer than three units free
  grants nothing, and a delegation that would be granted nothing of a meter is refused.
  Of 100 units a first child gets at most 40, a second beside it 20, and a third none until
  one of them ends.

  Time is not consumed by being shared, so `"seconds"` has no holds: a child's deadline is at
  most 40% of the time its parent has left.

  ## Where the limits come from

  `"tool_calls"` is the smaller of the version's `max_tool_calls` and the mission envelope's
  meter. `"prompt_tokens"` and `"output_tokens"` are the envelope's, and each is also bounded
  by the run's token budget (`budget_limit`), which the two share: a child holds the sum of
  the two there. Two amounts asked for that do not fit it together are refused like one that
  does not; when one is left out, the child holds at most 40% of what is free of it. A run with no limit on a
  meter has nothing to carve from, and cannot delegate.
  """

  @shared ["prompt_tokens", "output_tokens", "tool_calls"]
  @meters @shared ++ ["seconds"]

  @typedoc "A whole grant: each meter, and the tokens held of the parent's token budget."
  @type t :: %{String.t() => pos_integer()}

  @doc "The meters of a grant."
  @spec meters() :: [String.t()]
  def meters, do: @meters

  @doc """
  The most one child may be given of a meter, or nil for a meter with no limit.

      iex> AshAgent.Delegation.Grant.cap(100, 0, 0)
      40
      iex> AshAgent.Delegation.Grant.cap(100, 0, 40)
      20
      iex> AshAgent.Delegation.Grant.cap(100, 0, 60)
      0
      iex> AshAgent.Delegation.Grant.cap(2, 0, 0)
      0
      iex> AshAgent.Delegation.Grant.cap(nil, 10, 0)
      nil
  """
  @spec cap(integer() | nil, integer(), integer()) :: non_neg_integer() | nil
  def cap(nil, _used, _held), do: nil

  def cap(limit, used, held) do
    unspent = max(limit - used, 0)
    free = max(unspent - held, 0)
    keep = div(unspent * 2 + 4, 5)

    (free * 2) |> div(5) |> min(free - keep) |> max(0)
  end

  @doc """
  The grant for one child: what `asked` names of each meter, or the most it may have of a
  meter `asked` leaves out. `parent` is the run as read now, `limits` its version's limits,
  `child_limits` the child's version's.

  Asking for more than may be given is refused, with the most that may be; it is never cut
  down to fit.
  """
  @spec carve(map(), map(), map(), map(), DateTime.t()) :: {:ok, t()} | {:error, String.t()}
  def carve(parent, limits, child_limits, asked, now) do
    parent = counted(parent)
    tokens = cap(parent.budget_limit, parent.budget_spent, lent(parent))

    caps = %{
      "prompt_tokens" => least(cap_of(parent, limits, "prompt_tokens"), tokens),
      "output_tokens" => least(cap_of(parent, limits, "output_tokens"), tokens),
      "tool_calls" => cap_of(parent, limits, "tool_calls"),
      "seconds" => seconds(parent.deadline_at, now)
    }

    own = %{
      "prompt_tokens" => child_limits["token_budget"],
      "output_tokens" => child_limits["token_budget"],
      "tool_calls" => child_limits["max_tool_calls"],
      "seconds" => child_limits["deadline"]
    }

    with {:ok, grant} <- take(caps, own, asked),
         :ok <- together(asked, tokens, child_limits["token_budget"]) do
      joint = grant["prompt_tokens"] + grant["output_tokens"]

      {:ok,
       Map.put(grant, "tokens", joint |> least(tokens) |> least(child_limits["token_budget"]))}
    end
  end

  # Tokens spent by a call whose worker died before its step recorded them: no record splits
  # them, so both meters count them.
  defp counted(run) do
    split =
      for meter <- ["prompt_tokens", "output_tokens"], do: own(run, meter) + spent(run, meter)

    unsplit = max(run.budget_spent - Enum.sum(split), 0)

    %{
      run
      | prompt_tokens_used: run.prompt_tokens_used + unsplit,
        output_tokens_used: run.output_tokens_used + unsplit
    }
  end

  # The two token meters share one budget, so two amounts that each fit may not fit together.
  defp together(%{"prompt_tokens" => prompt, "output_tokens" => output}, tokens, own) do
    case take("tokens in all", tokens || prompt + output, own, prompt + output) do
      {:ok, _joint} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp together(_left_to_fill, _tokens, _own), do: :ok

  defp take(caps, own, asked) do
    Enum.reduce_while(@meters, {:ok, %{}}, fn meter, {:ok, grant} ->
      case take(meter, caps[meter], own[meter], asked[meter]) do
        {:ok, amount} -> {:cont, {:ok, Map.put(grant, meter, amount)}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp take(meter, nil, _own, _asked), do: {:error, "this run has no limit on #{meter} to share"}
  defp take(meter, 0, _own, _asked), do: {:error, "too few #{meter} are left to share"}

  defp take(meter, cap, own, asked) do
    most = least(cap, own)

    cond do
      is_nil(asked) ->
        {:ok, most}

      asked > cap ->
        {:error, "at most #{cap} #{meter} can be given, not #{asked}#{retry(meter)}"}

      asked > most ->
        {:error, "that agent may use at most #{most} #{meter}, not #{asked}#{retry(meter)}"}

      true ->
        {:ok, asked}
    end
  end

  # The refusal is the tool result a model reads, so it says how to call again.
  defp retry("tokens in all"), do: ": call again with less, or with only one of the two"
  defp retry(meter), do: ": call again with less, or leave #{meter} out to give the most"

  defp cap_of(run, limits, meter),
    do: cap(limit(run, limits, meter), own(run, meter) + spent(run, meter), held(run, meter))

  @doc "The limit of one shared meter of `run`, or nil."
  @spec limit(map(), map(), String.t()) :: integer() | nil
  def limit(run, limits, "tool_calls"),
    do: least((run.envelope || %{})["tool_calls"], limits["max_tool_calls"])

  def limit(run, _limits, meter), do: (run.envelope || %{})[meter]

  @doc """
  What the run's own recorded steps used of a shared meter. `"prompt_tokens"` leaves out those
  the provider read from its cache, as `budget_spent` does (`AshAgent.Run.Budget`).
  """
  @spec own(map(), String.t()) :: non_neg_integer()
  def own(run, "prompt_tokens"),
    do: max(run.prompt_tokens_used - run.cached_prompt_tokens_used, 0)

  def own(run, "output_tokens"), do: run.output_tokens_used
  def own(run, "tool_calls"), do: run.tool_call_count

  @doc "What the run's finished children were charged of a shared meter."
  @spec spent(map(), String.t()) :: non_neg_integer()
  def spent(run, meter), do: get_in(delegated(run), ["spent", meter]) || 0

  @doc "What is held of a shared meter for the run's children still at work."
  @spec held(map(), String.t()) :: non_neg_integer()
  def held(run, meter) do
    run
    |> delegated()
    |> Map.get("held", %{})
    |> Enum.sum_by(fn {_id, hold} -> hold[meter] || 0 end)
  end

  @doc "`delegated` with `grant` held for `child_id`."
  @spec hold(map(), Ash.UUID.t(), t()) :: map()
  def hold(run, child_id, grant) do
    run
    |> delegated()
    |> Map.update("held", %{child_id => Map.take(grant, @shared)}, fn held ->
      Map.put(held, child_id, Map.take(grant, @shared))
    end)
  end

  @doc "`delegated` with `child_id`'s hold released and `used` charged in its place."
  @spec settle(map(), Ash.UUID.t(), t()) :: map()
  def settle(run, child_id, used) do
    spent = Map.new(@shared, &{&1, spent(run, &1) + (used[&1] || 0)})

    run
    |> delegated()
    |> Map.put("spent", spent)
    |> Map.update("held", %{}, &Map.delete(&1, child_id))
  end

  @doc """
  What a child is charged when it ends: what it used, and for children of its own what they
  were charged, or all they hold when they are still at work (they are cancelled with it).

  A child whose model call was still open when it ended (its own lease still holds tokens)
  is charged at least its whole grant, because what that call used is not known yet. Tokens
  it spent that no record splits into prompt and output are charged to both meters. So a
  child that used less gives the rest back, and one whose last call overshot is charged what
  it used. `"seconds"` is how much of its time had passed at `now`.
  """
  @spec charge(map(), t(), DateTime.t()) :: t()
  def charge(child, grant, now) do
    used = used(child)

    used =
      if open_call?(child),
        do: grant |> Map.take(Map.keys(used)) |> Map.merge(used, fn _, a, b -> max(a, b) end),
        else: used

    left = if child.deadline_at, do: DateTime.diff(child.deadline_at, now, :second), else: 0
    Map.put(used, "seconds", max((grant["seconds"] || 0) - left, 0))
  end

  # The holds a run takes for its own calls are keyed by its own id, its children's by theirs.
  defp own_hold?({key, _tokens}, run), do: String.starts_with?(key, run.id)

  defp open_call?(child), do: Enum.any?(child.budget_holds || %{}, &own_hold?(&1, child))

  @doc """
  What a run used of each shared meter, and of tokens in all: its own use, and for its
  children what they were charged, or all they hold when they are still at work. Tokens no
  record splits into prompt and output count for both.
  """
  @spec used(map()) :: %{String.t() => non_neg_integer()}
  def used(child) do
    prompt = with_children(child, "prompt_tokens")
    output = with_children(child, "output_tokens")

    tokens = child.budget_spent + lent(child)
    unsplit = max(tokens - prompt - output, 0)

    %{
      "prompt_tokens" => prompt + unsplit,
      "output_tokens" => output + unsplit,
      "tool_calls" => with_children(child, "tool_calls"),
      "tokens" => tokens
    }
  end

  # What the run holds of its token budget for its children. A run that waits for its calls has
  # no model call open: a hold of its own is one a dead worker left.
  defp lent(run) do
    (run.budget_holds || %{})
    |> Enum.reject(&own_hold?(&1, run))
    |> Enum.sum_by(fn {_key, tokens} -> tokens end)
  end

  defp with_children(run, meter), do: own(run, meter) + spent(run, meter) + held(run, meter)

  defp delegated(run), do: Map.get(run, :delegated) || %{}

  defp seconds(nil, _now), do: nil

  defp seconds(deadline, now),
    do: deadline |> DateTime.diff(now, :second) |> max(0) |> Kernel.*(2) |> div(5)

  defp least(nil, other), do: other
  defp least(one, nil), do: one
  defp least(one, other), do: min(one, other)
end
