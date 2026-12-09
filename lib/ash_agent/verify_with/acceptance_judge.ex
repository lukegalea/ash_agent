# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.VerifyWith.AcceptanceJudge do
  @moduledoc """
  The default verifier judge: the question as an `ash_acceptance` judged criterion over
  the result, through `AshAcceptance.AgentRun.Judged` and the host's judge cascade
  (`AshAcceptance.Judge`).

  `ash_acceptance` is not a dependency of this package. When it is not loaded, every
  verdict is `insufficient`. The action's call is read as a one-step run whose answer is
  the result, and the criterion is judged over that answer only. The request's
  arguments are part of the claim.

  ## Options (`judge_opts`)

    * `:judge`: a ready `AshAcceptance.Judge`, or a zero-arity function returning
      `{:ok, judge}`. Pass one: without it the judge is loaded from
      `config :ash_acceptance, :judge` and readied (with its canary) on every call.
  """

  @behaviour AshAgent.VerifyWith.Judge

  # Reached by name at run time: ash_acceptance is not a dependency of this package.
  @judged [AshAcceptance, AgentRun, Judged]

  @impl true
  def verify(criterion, evidence, opts) do
    if Code.ensure_loaded?(acceptance(:judged)) do
      judged(criterion, evidence, opts)
    else
      {:ok, %{"verdict" => "insufficient", "reasons" => ["ash_acceptance is not loaded"]}}
    end
  end

  defp judged(criterion, evidence, opts) do
    with {:ok, judge} <- judge(opts[:judge]),
         {:ok, run} <- run(evidence) do
      acceptance(:judged).verdict(judge, claim(criterion, evidence), [run])
    end
  end

  defp judge(nil) do
    module = acceptance(:judge)
    with {:ok, judge} <- module.load(), do: module.ready(judge)
  end

  defp judge(fun) when is_function(fun, 0), do: fun.()
  defp judge(judge), do: {:ok, judge}

  defp run(evidence) do
    acceptance(:agent_run).new(%{
      "id" => "verify:#{evidence["resource"]}.#{evidence["action"]}",
      "agent" => "#{evidence["resource"]}.#{evidence["action"]}",
      "status" => "completed",
      "answer" => evidence["result"]
    })
  end

  defp acceptance(:judged), do: Module.concat(@judged)
  defp acceptance(:judge), do: Module.concat([AshAcceptance, Judge])
  defp acceptance(:agent_run), do: Module.concat([AshAcceptance, AgentRun])

  defp claim(criterion, evidence) do
    %{
      "id" => criterion["id"],
      "version" => criterion["version"],
      "wording" => wording(criterion["question"], evidence["request"]),
      "kinds" => ["answer"]
    }
  end

  defp wording(question, request) when request == %{}, do: question

  defp wording(question, request) do
    args = Enum.map_join(request, "; ", fn {name, value} -> "#{name}: #{text(value)}" end)
    "#{question} Request: #{args}"
  end

  defp text(value) when is_binary(value), do: value
  defp text(value), do: inspect(value, limit: 50, printable_limit: 2_000)
end
