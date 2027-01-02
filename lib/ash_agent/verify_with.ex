# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.VerifyWith do
  @moduledoc """
  Extract, then verify: a declared verifier question judged over a prompt-backed
  action's result after the action succeeds, and recorded with it.

  A model can extract a value; whether that value answers the request is a second,
  cheaper question a judge can rule on. Declare it on the action as a preparation
  (`AshAgent.Preparations.VerifyWith`); the package runs it after the action, builds a
  verdict entry, emits it as telemetry and hands it to the host's recorder.

  The recorder runs once the action has answered, in an `after_action` hook. In an action
  with no transaction a crash between the two leaves the result without its verdict. In one
  that runs in a transaction (its own or a caller's) the recorder runs before the commit: an
  action rolled back afterwards may already have been recorded, and a recorder that writes in
  the same database is rolled back with it.

      action :compose_reply, :map do
        argument :request, :string, allow_nil?: false
        run prompt(...)

        prepare {AshAgent.Preparations.VerifyWith,
                 question: "The result answers the request.",
                 against: [:request],
                 on_low: :record}
      end

  ## The verdict

  The verdict vocabulary is that of `ash_acceptance`'s judged criteria:

  | verdict | meaning |
  |---|---|
  | `met` | the judge admitted that the result supports the claim |
  | `not_met` | the judge admitted that the result contradicts it |
  | `review` | the judge answered, but nothing admits its answer: a person decides |
  | `insufficient` | no judge, nothing to judge, or the judge failed |

  Only `met` passes: every other verdict is *low*. Unknown never passes.

  ## What a low verdict does (`on_low`)

    * `:record` (default): advisory. The result is returned unchanged; the verdict is
      recorded.
    * `:flag`: the result is returned with the entry under `:verification`, when the
      result is a map (or a struct with a `:verification` field). Other results are
      returned unchanged, and the entry says why it could not be attached.
    * `{:route, action}`: the resource's `action` is run with the entry under
      `verification` and the result under `subject`, as far as it accepts those
      arguments, as the same actor and tenant (a review queue, for example). The result
      is returned unchanged whether the route succeeds, fails, exits or throws, and the
      entry's `routed` says which. A route inside a transaction is the exception (below).

  The preparation never fails the action, but for a route that fails in a transaction. A
  judge is advisory by default: a deterministic validation remains the safety gate.

  ### A route in a transaction

  When the judged action runs in a transaction (`transaction? true`, or a caller's on the
  data layer of the resource or of its `touches_resources`), the route runs in it too. A
  route that raises, exits, throws or is rolled back then fails the judged action, and
  nothing either wrote is kept and no entry is recorded: to go on would commit what the
  route wrote before it failed. To keep the result whatever the route does, leave the judged
  action without a transaction; a route with `transaction? true` then has one of its own.

  On a resource without a data layer, name the resources it writes in `touches_resources`
  too; otherwise there is no transaction to roll back, and a caller's is not recognised.

  A review action without `transaction? true` that answers `{:error, _}` is not rolled back
  by Ash: the rows it wrote are kept, and `routed` says that it failed. So declare
  `transaction? true` on a review action that writes.

  Two failures are not the preparation's to handle: a SQL error in the route fails a
  transactional judged action whatever the route answers, and a linked task that dies in the
  route ends the process that called the judged action.

  ## The entry

  A map with string keys: `id`, `version`, `question`, `verdict`, `low`, `reasons`,
  `cited`, `resource`, `action`, `lineage` (`AshAgent.Lineage.from_context/1`: the
  agent run that called the action, or `nil`), and `routed`/`flagged` when those ran.

  When the judge, the route or the recorder raised, the reason, `routed` and the log line
  name the exception's type and never its message, which may quote what was judged. Of
  another term a judge exits with or returns they name an atom, or a tuple's leading atom,
  and nothing else. A judge says more by returning `{:error, reason}` with a text or an
  exception of its own: both are recorded as it gives them. An Ash error is named by its type.

  ## Telemetry

  `[:ash_agent, :verify_with, :verdict]` with measurement `duration` (native time
  units) and metadata `%{entry: entry, resource: resource, action: action}`.

  ## Host configuration

      config :ash_agent, AshAgent.VerifyWith,
        judge: MyApp.VerifyJudge,        # an AshAgent.VerifyWith.Judge; default AcceptanceJudge
        recorder: MyApp.VerifyRecorder   # an AshAgent.VerifyWith.Recorder; default none

  Both can also be given per action (`judge:`, `recorder:`, `judge_opts:`).
  """

  alias AshAgent.Storable

  require Logger

  @verdicts ~w(met not_met review insufficient)

  @doc "The verdicts an entry may carry."
  @spec verdicts() :: [String.t()]
  def verdicts, do: @verdicts

  @doc "Whether `verdict` is low: anything but `met`."
  @spec low?(String.t()) :: boolean()
  def low?(verdict), do: verdict != "met"

  @doc false
  @spec config(atom()) :: term()
  def config(key), do: ScopedEnv.get_env(:ash_agent, __MODULE__, []) |> Keyword.get(key)

  # What the preparation and a tool result's check (`AshAgent.Run.ToolResult`) share.

  @doc false
  @spec criterion(Ash.Resource.t(), atom(), keyword()) :: map()
  def criterion(resource, action, opts) do
    %{
      "id" => opts[:id] || "#{inspect(resource)}.#{action}.verify",
      "version" => opts[:version],
      "question" => opts[:question]
    }
  end

  # What was judged, as digests of the request the claim was judged against and the result
  # it judged. A recorder keyed on the criterion alone cannot tell two runs apart; a
  # recorder keyed on this cannot confuse them.
  @doc false
  @spec subject_digest(map()) :: map()
  def subject_digest(evidence) do
    digest = fn value ->
      :crypto.hash(:sha256, :erlang.term_to_binary(value)) |> Base.encode16(case: :lower)
    end

    %{"request" => digest.(evidence["request"]), "result" => digest.(evidence["result"])}
  end

  @doc """
  The verdict of `judge` (or the configured one, or `AshAgent.VerifyWith.AcceptanceJudge`)
  on `criterion` over `evidence`: `verdict`, `low`, `reasons` and `cited`. Whatever the
  judge does, the answer is one of `verdicts/0`; a judge that fails, raises or answers
  outside the vocabulary is `insufficient`, with the reason.
  """
  @spec judge(module() | nil, map(), map(), keyword() | nil) :: map()
  def judge(judge, criterion, evidence, judge_opts) do
    judge = judge || config(:judge) || AshAgent.VerifyWith.AcceptanceJudge

    judge.verify(criterion, evidence, judge_opts || [])
    |> read()
  rescue
    error -> insufficient("the judge raised: #{Storable.raised(error)}")
  catch
    kind, reason -> insufficient("the judge exited: #{exited(kind, reason)}")
  end

  defp read({:ok, %{"verdict" => verdict} = v}) when is_binary(verdict) do
    if verdict in @verdicts do
      %{
        "verdict" => verdict,
        "low" => low?(verdict),
        "reasons" => List.wrap(v["reasons"]),
        "cited" => List.wrap(v["cited"])
      }
    else
      insufficient("the judge returned an unknown verdict")
    end
  end

  defp read({:ok, _other}), do: insufficient("the judge returned no verdict")
  defp read({:error, reason}), do: insufficient("the judge failed: #{returned(reason)}")

  defp read(_other),
    do: insufficient("the judge returned neither {:ok, verdict} nor {:error, reason}")

  defp insufficient(reason),
    do: %{"verdict" => "insufficient", "low" => true, "reasons" => [reason], "cited" => []}

  # A reason the judge chose to return. An Ash error may wrap what an action raised, so it
  # is named by its type, as a raised one is.
  defp returned(reason) when is_binary(reason), do: Storable.text(reason)

  defp returned(%{__exception__: true} = error) do
    if Ash.Error.ash_error?(error), do: Storable.raised(error), else: Storable.reason(error)
  end

  defp returned(reason), do: name(reason)

  @doc false
  # What an exit or a throw is recorded as: its kind, and its type and never its value.
  @spec exited(:exit | :throw, term()) :: String.t()
  def exited(kind, reason), do: "#{kind}, #{name(reason)}"

  defp name(%_{} = struct), do: Storable.raised(struct)
  defp name(reason) when is_atom(reason), do: inspect(reason)

  defp name(reason) when is_tuple(reason) and tuple_size(reason) > 0 and is_atom(elem(reason, 0)),
    do: inspect(elem(reason, 0))

  defp name(_reason), do: "a reason that is not text"

  @doc """
  Hands `entry` to `recorder` (or the configured one; none records nothing), with
  `source`: the action input, or for a tool result the run's tool context. A recorder
  that raises or exits is logged and never fails what it records.
  """
  @spec record(module() | nil, map(), term()) :: :ok
  def record(recorder, entry, source) do
    case recorder || config(:recorder) do
      nil -> :ok
      recorder -> recorded(recorder, entry, source)
    end
  end

  defp recorded(recorder, entry, source) do
    recorder.record(entry, source)
    :ok
  rescue
    error ->
      Logger.warning("AshAgent.VerifyWith: the recorder raised: #{Storable.raised(error)}")
      :ok
  catch
    kind, reason ->
      Logger.warning("AshAgent.VerifyWith: the recorder exited: #{exited(kind, reason)}")
      :ok
  end
end
