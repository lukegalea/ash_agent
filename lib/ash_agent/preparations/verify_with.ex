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

  alias AshAgent.{Storable, VerifyWith}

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
    criterion = VerifyWith.criterion(resource, action, opts)

    evidence = %{
      "result" => result,
      "request" =>
        Map.new(opts[:against], &{to_string(&1), Ash.ActionInput.get_argument(input, &1)}),
      "resource" => inspect(resource),
      "action" => to_string(action)
    }

    entry =
      criterion
      |> Map.merge(VerifyWith.judge(opts[:judge], criterion, evidence, opts[:judge_opts]))
      |> Map.merge(%{
        "resource" => inspect(resource),
        "action" => to_string(action),
        "subject" => VerifyWith.subject_digest(evidence),
        "lineage" => AshAgent.Lineage.from_context(input.context)
      })

    {result, entry} = on_low(opts[:on_low], entry, result, input, context)

    :telemetry.execute(
      [:ash_agent, :verify_with, :verdict],
      %{duration: System.monotonic_time() - started},
      %{entry: entry, resource: resource, action: action}
    )

    VerifyWith.record(opts[:recorder], entry, input)
    result
  end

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
        {:error, error} -> "failed: #{Storable.raised(error)}"
      end
    else
      "failed: #{inspect(input.resource)} has no action #{inspect(action)}"
    end
  rescue
    error ->
      let_through(action, input, :error, error, __STACKTRACE__)
      "failed: #{Storable.raised(error)}"
  catch
    kind, reason ->
      let_through(action, input, kind, reason, __STACKTRACE__)
      "failed: #{VerifyWith.exited(kind, reason)}"
  end

  # In a transaction the route shares with the judged action, what ended the route ends that
  # action too: going on would commit the rows the route wrote before it failed. Ash rolls a
  # failed action back with a throw, so this is also how a rollback reaches its transaction.
  defp let_through(action, input, kind, reason, stacktrace) do
    route = Ash.Resource.Info.action(input.resource, action)

    if [input.resource | touched(input.action) ++ touched(route)]
       |> Enum.any?(&Ash.DataLayer.in_transaction?/1),
       do: :erlang.raise(kind, reason, stacktrace)
  end

  defp touched(action), do: Map.get(action || %{}, :touches_resources) || []
end
