# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.ToolResult do
  @moduledoc """
  What a tool call's result becomes before a run's model reads it: the checks the target's
  effects declaration names.

    1. **Result checks** (`result_checks`, `AshAgent.ResultCheck`), in order. The first that
       refuses withholds the result; the rest are not run, and neither is the judge.
    2. **A verifier question** (`verify_with`, `AshAgent.VerifyWith`), judged over the
       result and the call's inputs named in `against`. Its entry is emitted as
       `[:ash_agent, :verify_with, :verdict]` and handed to the recorder whatever the
       verdict. A verdict other than `met` then does what `on_low` says: `:record` passes
       the result, `:flag` shows the verdict beside it, `:reject` withholds it. Unknown
       never passes: a judge that fails is `insufficient`.

  A withheld result is answered with `{"error": "result withheld", "code": ...}`, as a
  tool error the model reads and can act on, and the run goes on. Only a result the tool
  produced is checked: a call that was refused or failed is answered as it was.

  ## Where it runs

  The answer is the tool result the run journals, so a replayed conversation reads the
  checked result, never the tool's own, and is not checked again.

    * An **in-loop read** is checked in the callback the step hands ash_ai's tool loop
      (`AshAgent.Run.Toolset`), so the loop's tool message is the checked result; when
      its worker died before that message was journaled, the read is run again and
      checked again before the next model call.
    * A **governed call**'s recorded result is checked when the step answers the call. Its
      effect is never run again: a result that is withheld is still the invocation's.

  Every tool the step offers is built by this package and called through its own
  callback, so the check needs nothing from ash_ai: the loop reads what the callback
  returns.
  """

  alias AshAgent.Effects.Effect
  alias AshAgent.VerifyWith

  @doc """
  Checks `content`, the text a tool produced for a call with inputs `input`, against the
  declaration of `tool`'s target. `context` is the tool context the loop gives its tools
  (`actor`, `tenant`, `context`). `{:ok, content}` is what the model reads;
  `{:error, content}` a withheld result.
  """
  @spec screen(map(), map(), String.t(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def screen(%{resolved: %{effect: effect}} = tool, input, content, context) do
    verify_with = Effect.verify_with(effect)

    if effect.result_checks == [] and is_nil(verify_with) do
      {:ok, content}
    else
      result = decode(content)
      call = %{tool: tool.name, target: tool.target, input: input || %{}}

      case checked(effect.result_checks, result, call) do
        :ok ->
          verified(verify_with, tool, call, result, content, context)

        {:withheld, check, reason} ->
          withheld(%{code: "result_check", check: check, reason: reason})
      end
    end
  end

  @doc false
  # What a check reads of a tool's text: the JSON it is, or the text.
  def decode(content) when is_binary(content) do
    case Jason.decode(content) do
      {:ok, decoded} -> decoded
      {:error, _not_json} -> content
    end
  end

  def decode(content), do: content

  # --- result checks -------------------------------------------------------

  @doc false
  # A tool program holds its tools' answers to the same checks (`AshAgent.Program.Types`).
  def checked(checks, result, call) do
    Enum.reduce_while(checks, :ok, fn spec, :ok ->
      {module, opts} = spec(spec)

      case rule(module, result, call, opts) do
        :ok -> {:cont, :ok}
        {:reject, reason} -> {:halt, {:withheld, inspect(module), reason}}
      end
    end)
  end

  defp spec({module, opts}), do: {module, opts}
  defp spec(module), do: {module, []}

  # The kind of a failure, never its message: the message can quote the result.
  defp rule(module, result, call, opts) do
    case module.check(result, call, opts) do
      :ok -> :ok
      {:reject, reason} when is_binary(reason) -> {:reject, reason}
      _no_ruling -> {:reject, "the check gave no ruling"}
    end
  rescue
    error in UndefinedFunctionError ->
      if error.module == module,
        do: {:reject, "the check is not loaded"},
        else: {:reject, "the check raised #{inspect(error.__struct__)}"}

    error ->
      {:reject, "the check raised #{inspect(error.__struct__)}"}
  catch
    kind, _reason -> {:reject, "the check #{kind}"}
  end

  # --- the verifier question -----------------------------------------------

  defp verified(nil, _tool, _call, _result, content, _context), do: {:ok, content}

  defp verified(opts, tool, call, result, content, context) do
    started = System.monotonic_time()
    %{resource: resource, action: %{name: action}} = tool.resolved
    criterion = VerifyWith.criterion(resource, action, opts)

    evidence = %{
      "result" => result,
      "request" => Map.new(opts[:against], &{to_string(&1), input(call.input, &1)}),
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
        "lineage" => AshAgent.Lineage.from_context(context[:context]),
        "on_low" => Atom.to_string(opts[:on_low])
      })

    :telemetry.execute(
      [:ash_agent, :verify_with, :verdict],
      %{duration: System.monotonic_time() - started},
      %{entry: entry, resource: resource, action: action}
    )

    VerifyWith.record(opts[:recorder], entry, Map.take(context, [:actor, :tenant, :context]))
    on_low(opts[:on_low], entry, result, content)
  end

  defp input(input, name), do: Map.get(input, to_string(name), Map.get(input, name))

  defp on_low(_on_low, %{"low" => false}, _result, content), do: {:ok, content}
  defp on_low(:record, _entry, _result, content), do: {:ok, content}

  defp on_low(:flag, entry, result, _content) do
    {:ok,
     Jason.encode!(%{
       result: result,
       verification: Map.take(entry, ["question", "verdict", "reasons"])
     })}
  end

  # The reasons are left out: a judge's reasons can quote the result it withholds.
  defp on_low(:reject, entry, _result, _content) do
    withheld(%{code: "verify_with", verdict: entry["verdict"], question: entry["question"]})
  end

  defp withheld(fields), do: {:error, Jason.encode!(Map.put(fields, :error, "result withheld"))}
end
