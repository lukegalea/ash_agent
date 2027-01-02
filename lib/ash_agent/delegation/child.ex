# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Delegation.Child do
  @moduledoc """
  What a step asks about delegation (`AshAgent.Delegation`). Every function answers "nothing
  to do" for a run whose resource does not include that fragment, so the run's own code asks
  without knowing whether the host delegates.
  """

  require Ash.Query

  alias AshAgent.Delegation.{Grant, Refusal, Report}
  alias AshAgent.Invocation.Target
  alias AshAgent.Run.{Info, Journal, Toolset}

  @none_left "you have no tool calls left: answer with what you have"
  @final [:completed, :failed, :cancelled]

  # What an envelope (`AshAgent.Delegation.Report.envelope/2`) says of a child, its output aside.
  @told [:status, :failure_class, :error_code, :agent_key, :delegation, :tainted?]

  @doc "Whether `resource` includes the `AshAgent.Delegation` fragment."
  @spec adopted?(Ash.Resource.t() | Spark.Dsl.t()) :: boolean()
  def adopted?(resource), do: AshAgent.Delegation.Dsl in Spark.extensions(resource)

  @doc "Whether `run` was started by another run's `delegate` call."
  @spec child?(Ash.Resource.record()) :: boolean()
  def child?(run), do: adopted?(run.__struct__) and not is_nil(run.parent_run_id)

  @doc """
  Whether a `delegate` call failed only because another write to the run that asked came first
  (a sibling starting or ending, or a person). Its transaction was taken back whole, so the
  executor runs it again.
  """
  @spec contended?(Target.t(), term()) :: boolean()
  def contended?(target, error) do
    target.action.name == :delegate and adopted?(target.resource) and Refusal.stale?(error)
  end

  @doc """
  How often a write that belongs to a child is made again while other writes to the run above
  it come first. Every time one of them was made, so it ends.
  """
  @spec attempts() :: pos_integer()
  def attempts, do: 50

  @doc "The states a run does not leave."
  @spec final() :: [atom()]
  def final, do: @final

  @doc "The target name of the `delegate` action of `resource`."
  @spec target(Ash.Resource.t()) :: String.t()
  def target(resource), do: Target.name(resource, :delegate)

  @doc """
  Whether `version` just coordinates: every tool it holds is `delegate` or an in-loop read.
  """
  @spec coordinator?(Ash.Resource.t(), Ash.Resource.record()) :: boolean()
  def coordinator?(resource, version) do
    delegate = target(resource)

    Enum.all?(version.toolset || [], fn %{"target" => name} ->
      name == delegate or
        case Target.resolve(name) do
          {:ok, target} -> Toolset.in_loop?(target)
          {:error, _message} -> false
        end
    end)
  end

  @doc """
  `toolset` with only the tools the run was started with, when it is a child. A tool is kept
  while its target still has the digest recorded at the start. A child whose record names no
  tools has none.
  """
  @spec narrow(Toolset.t(), Ash.Resource.record()) :: Toolset.t()
  def narrow(toolset, run) do
    if child?(run) do
      allowed =
        for %{"target" => target, "target_digest" => digest} <- tools(run.delegation),
            into: MapSet.new(),
            do: {target, digest}

      Toolset.filter(toolset, &MapSet.member?(allowed, {&1.target, Target.digest(&1.resolved)}))
    else
      toolset
    end
  end

  defp tools(%{"tools" => tools}) when is_list(tools), do: tools
  defp tools(_none), do: []

  @doc """
  How many tool calls the run may have made in all, or nil when it is not a child. A child's
  tool calls are its parent's budget, so the call after the last is refused where it is
  made; any other run is stopped at its next claim.
  """
  @spec call_limit(Ash.Resource.record()) :: integer() | nil
  def call_limit(run) do
    if child?(run) do
      limit = Grant.limit(run, %{}, "tool_calls") || 0
      limit - Grant.spent(run, "tool_calls") - Grant.held(run, "tool_calls")
    end
  end

  @doc """
  The calls of the last model turn in `messages` that are past what the run was given, by id:
  those a step answers with `no_calls_left/0` instead of running them after a worker died.
  """
  @spec calls_past_limit(Ash.Resource.record(), [map()]) :: [String.t()]
  def calls_past_limit(run, messages) do
    with limit when is_integer(limit) <- call_limit(run),
         [last | earlier] <- messages |> turns() |> Enum.reverse() do
      before = earlier |> Enum.map(&length/1) |> Enum.sum()
      last |> Enum.drop(max(limit - before, 0)) |> Enum.map(& &1.id)
    else
      _none -> []
    end
  end

  @doc """
  The loop's approval rule, with every call past what the run was given denied. `messages`
  is the conversation before the turn the rule is asked about.
  """
  @spec limited((map(), map() -> term()), Ash.Resource.record(), [map()]) ::
          (map(), map() -> term())
  def limited(approver, run, messages) do
    case call_limit(run) do
      nil ->
        approver

      limit ->
        made = :counters.new(1, [])
        :counters.put(made, 1, messages |> turns() |> Enum.map(&length/1) |> Enum.sum())

        fn call, context ->
          :counters.add(made, 1, 1)

          if :counters.get(made, 1) > limit,
            do: {:deny, @none_left},
            else: approver.(call, context)
        end
    end
  end

  defp turns(messages) do
    for %{role: :assistant, tool_calls: [_ | _] = calls} <- messages, do: calls
  end

  @doc "How many tool calls the turns in the run's journal hold."
  @spec calls_made(Ash.Resource.record(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def calls_made(run, opts) do
    run.__struct__
    |> Info.step()
    |> Ash.Query.filter(run_id == ^run.id and role == :assistant)
    |> Ash.Query.select([:tool_calls])
    |> Ash.read(opts)
    |> case do
      {:ok, steps} -> {:ok, Enum.sum_by(steps, &length(&1.tool_calls || []))}
      {:error, error} -> {:error, error}
    end
  end

  @doc "What a call past the run's last is answered with."
  @spec no_calls_left() :: String.t()
  def no_calls_left, do: Jason.encode!(%{error: @none_left})

  @doc "What the run has used of a meter, what its children were given included."
  @spec used(Ash.Resource.record(), String.t()) :: non_neg_integer()
  def used(run, meter),
    do: Grant.own(run, meter) + Grant.spent(run, meter) + Grant.held(run, meter)

  @doc """
  The tool results of `run` a report may cite: `{"step:<seq>", tool name}` each.
  """
  @spec citable(Ash.Resource.record(), keyword()) ::
          {:ok, [{String.t(), String.t()}]} | {:error, term()}
  def citable(run, opts) do
    with {:ok, steps} <- Journal.steps(run, opts) do
      names =
        for step <- steps,
            call <- step.tool_calls || [],
            into: %{},
            do: {call["id"], call["name"]}

      {:ok,
       for %{role: :tool, parts: parts, seq: seq} <- steps do
         {"step:#{seq}", Map.get(names, call_id(parts), "tool")}
       end}
    end
  end

  defp call_id(parts) when is_list(parts) do
    case AshAi.Transcript.from_parts(parts) do
      [%{tool_call_id: id} | _] -> id
      _other -> nil
    end
  end

  defp call_id(_sealed), do: nil

  @doc """
  What the finished invocation `row` of a `delegate` call tells the model, and whether the
  child took in anything from outside. Nil when `row` is not a delegation that started a
  child: a refusal, or any other call, reads as it always did.
  """
  @spec outcome(Ash.Resource.record(), Ash.Resource.record(), keyword()) ::
          {map(), boolean()} | nil
  def outcome(run, row, opts) do
    if adopted?(run.__struct__) and row.target == target(run.__struct__) do
      case find(run.__struct__, row.id, opts) do
        nil -> nil
        child -> {envelope(row, child, opts), child.tainted?}
      end
    end
  end

  @doc """
  Whether the actor of `opts` may read the child the `delegate` call `row` of `run` started, and
  all of it that `outcome/3` tells: its status, its budget and its output. True when it
  started none.
  """
  @spec seen?(Ash.Resource.record(), Ash.Resource.record(), keyword()) :: boolean()
  def seen?(%resource{}, row, opts) do
    with true <- adopted?(resource) and row.target == target(resource),
         %{id: id} <- find(resource, row.id, tenant: opts[:tenant]) do
      case Ash.get(resource, id, Keyword.put(opts, :not_found_error?, false)) do
        {:ok, %{} = child} ->
          told = [Journal.value(child, :output, opts) | Enum.map(@told, &Map.get(child, &1))]
          not Enum.any?(told, &match?(%Ash.ForbiddenField{}, &1))

        _hidden ->
          false
      end
    else
      _no_child -> true
    end
  end

  @doc "The run the invocation `invocation_id` started, or nil."
  @spec find(Ash.Resource.t(), Ash.UUID.t(), keyword()) :: Ash.Resource.record() | nil
  def find(resource, invocation_id, opts) do
    resource
    |> Ash.Query.filter(delegated_by_id == ^invocation_id)
    |> Ash.read_one!(tenant: opts[:tenant], authorize?: false)
  end

  # The report is read from the child's own row, which only its own step writes, never from the
  # result of the invocation, which any caller of `complete_external` can. One that can no
  # longer be read is a report that cannot be.
  defp envelope(
         %{status: :succeeded},
         %{status: :completed} = child,
         opts
       ),
       do: Report.envelope(child, Journal.value(child, :output, opts))

  # A child that ended without success says how; one the invocation did not wait for (it ran
  # past its deadline, or someone closed the invocation) never reported, whatever it did since.
  defp envelope(_row, %{status: status} = child, _opts) when status in [:failed, :cancelled],
    do: Report.envelope(child, nil)

  defp envelope(row, child, _opts) do
    child
    |> Report.envelope(nil)
    |> Map.merge(%{
      "status" => "failed",
      "reason" => "no report: #{row.failure_class || row.status}"
    })
  end

  @doc "The grant recorded on a child, or an empty one."
  @spec grant(Ash.Resource.record()) :: map()
  def grant(%{delegation: %{"grant" => %{} = grant}}), do: grant
  def grant(_run), do: %{}
end
