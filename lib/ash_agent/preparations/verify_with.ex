# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Preparations.VerifyWith do
  @schema [
    question: [type: :string, required: true, doc: "The claim the result must support."],
    id: [type: :string, doc: "The criterion id. Default `<resource>.<action>.verify`."],
    version: [type: :pos_integer, default: 1, doc: "The criterion version."],
    against: [type: {:list, :atom}, default: [], doc: "Arguments the claim is judged against."],
    on_low: [type: :any, default: :record, doc: "`:record`, `:flag` or `{:route, action}`."],
    judge: [
      type: :atom,
      doc:
        "An `AshAgent.VerifyWith.Judge`. Default from config, else `AshAgent.VerifyWith.AcceptanceJudge`."
    ],
    judge_opts: [type: :keyword_list, default: [], doc: "Passed to the judge."],
    recorder: [
      type: :atom,
      doc: "An `AshAgent.VerifyWith.Recorder`. Default from config, else none."
    ]
  ]

  @moduledoc """
  Declares a verifier question on a generic action: after the action succeeds, the
  question is judged over its result and the verdict is recorded. See
  `AshAgent.VerifyWith` for the verdict, `on_low` and the entry.

  ## Options

  #{Spark.Options.docs(@schema)}
  """

  use Ash.Resource.Preparation

  require Logger

  alias AshAgent.VerifyWith
  alias AshAgent.VerifyWith.AcceptanceJudge

  @impl true
  def supports(_opts), do: [Ash.ActionInput]

  @impl true
  def init(opts) do
    with {:ok, opts} <- Spark.Options.validate(opts, @schema),
         :ok <- on_low(opts[:on_low]) do
      {:ok, opts}
    else
      {:error, %Spark.Options.ValidationError{message: message}} -> {:error, message}
      {:error, message} -> {:error, message}
    end
  end

  defp on_low(:record), do: :ok
  defp on_low(:flag), do: :ok
  defp on_low({:route, action}) when is_atom(action), do: :ok

  defp on_low(other),
    do: {:error, "on_low must be :record, :flag or {:route, action}, got: #{inspect(other)}"}

  @impl true
  def prepare(%Ash.ActionInput{} = input, opts, context) do
    Ash.ActionInput.after_action(input, fn input, result ->
      {:ok, verify(input, result, opts, context)}
    end)
  end

  @doc false
  @spec verify(Ash.ActionInput.t(), term(), keyword(), map()) :: term()
  def verify(input, result, opts, context) do
    started = System.monotonic_time()
    resource = input.resource
    action = input.action.name
    criterion = criterion(resource, action, opts)

    evidence = %{
      "result" => result,
      "request" =>
        Map.new(opts[:against], &{to_string(&1), Ash.ActionInput.get_argument(input, &1)}),
      "resource" => inspect(resource),
      "action" => to_string(action)
    }

    entry =
      criterion
      |> Map.merge(judge(opts, criterion, evidence))
      |> Map.merge(%{
        "resource" => inspect(resource),
        "action" => to_string(action),
        "subject" => subject_digest(evidence),
        "lineage" => AshAgent.Lineage.from_context(input.context)
      })

    {result, entry} = on_low(opts[:on_low], entry, result, input, context)

    :telemetry.execute(
      [:ash_agent, :verify_with, :verdict],
      %{duration: System.monotonic_time() - started},
      %{entry: entry, resource: resource, action: action}
    )

    record(opts[:recorder] || VerifyWith.config(:recorder), entry, input)
    result
  end

  defp criterion(resource, action, opts) do
    %{
      "id" => opts[:id] || "#{inspect(resource)}.#{action}.verify",
      "version" => opts[:version],
      "question" => opts[:question]
    }
  end

  # What was judged, as digests of the request the claim was judged against and the result
  # it judged. A recorder keyed on the criterion alone cannot tell two runs apart; a
  # recorder keyed on this cannot confuse them.
  defp subject_digest(evidence) do
    digest = fn value ->
      :crypto.hash(:sha256, :erlang.term_to_binary(value)) |> Base.encode16(case: :lower)
    end

    %{"request" => digest.(evidence["request"]), "result" => digest.(evidence["result"])}
  end

  defp judge(opts, criterion, evidence) do
    judge = opts[:judge] || VerifyWith.config(:judge) || AcceptanceJudge

    judge.verify(criterion, evidence, opts[:judge_opts])
    |> read()
  rescue
    error -> insufficient("the judge raised: #{Exception.message(error)}")
  catch
    kind, reason -> insufficient("the judge exited: #{inspect({kind, reason})}")
  end

  defp read({:ok, %{"verdict" => verdict} = v}) when is_binary(verdict) do
    if verdict in VerifyWith.verdicts() do
      %{
        "verdict" => verdict,
        "low" => VerifyWith.low?(verdict),
        "reasons" => List.wrap(v["reasons"]),
        "cited" => List.wrap(v["cited"])
      }
    else
      insufficient("the judge returned an unknown verdict: #{inspect(verdict)}")
    end
  end

  defp read({:ok, other}), do: insufficient("the judge returned no verdict: #{inspect(other)}")
  defp read({:error, reason}), do: insufficient("the judge failed: #{describe(reason)}")
  defp read(other), do: insufficient("the judge returned #{inspect(other)}")

  defp describe(%{__exception__: true} = error), do: Exception.message(error)
  defp describe(reason), do: inspect(reason)

  defp insufficient(reason),
    do: %{"verdict" => "insufficient", "low" => true, "reasons" => [reason], "cited" => []}

  defp on_low(_on_low, %{"low" => false} = entry, result, _input, _context), do: {result, entry}
  defp on_low(:record, entry, result, _input, _context), do: {result, entry}

  defp on_low(:flag, entry, result, _input, _context) do
    cond do
      is_struct(result) and Map.has_key?(result, :verification) ->
        entry = Map.put(entry, "flagged", true)
        {%{result | verification: entry}, entry}

      is_map(result) and not is_struct(result) ->
        entry = Map.put(entry, "flagged", true)
        {Map.put(result, :verification, entry), entry}

      true ->
        {result, Map.put(entry, "flagged", "not attached: the result is not a map")}
    end
  end

  defp on_low({:route, action}, entry, result, input, context) do
    {result, Map.put(entry, "routed", route(action, entry, result, input, context))}
  end

  defp route(action, entry, result, input, context) do
    accepted =
      input.resource
      |> Ash.Resource.Info.action(action)
      |> case do
        nil -> nil
        %{arguments: arguments} -> MapSet.new(arguments, & &1.name)
      end

    if accepted do
      args =
        %{verification: entry, subject: result}
        |> Map.filter(fn {name, _value} -> MapSet.member?(accepted, name) end)

      input.resource
      |> Ash.ActionInput.for_action(action, args,
        actor: context.actor,
        tenant: context.tenant,
        authorize?: context.authorize?
      )
      |> Ash.run_action()
      |> case do
        :ok -> "ok"
        {:ok, _} -> "ok"
        {:error, error} -> "failed: #{describe(error)}"
      end
    else
      "failed: #{inspect(input.resource)} has no action #{inspect(action)}"
    end
  rescue
    error -> "failed: #{Exception.message(error)}"
  end

  defp record(nil, _entry, _input), do: :ok

  defp record(recorder, entry, input) do
    recorder.record(entry, input)
    :ok
  rescue
    error ->
      Logger.warning("AshAgent.VerifyWith: the recorder raised: #{Exception.message(error)}")
      :ok
  catch
    kind, reason ->
      Logger.warning("AshAgent.VerifyWith: the recorder exited: #{inspect({kind, reason})}")
      :ok
  end
end
