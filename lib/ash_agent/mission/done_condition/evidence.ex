# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.DoneCondition.Evidence do
  @moduledoc """
  The default evidence of a run under a mission: the run, its steps and its invocations,
  read from the host's resources and given to `AshAcceptance.AgentRun.Records.from_records/4`
  (reached by name at run time; this package does not depend on it), with the run read as
  completed and the cast answer as its answer. What the host seals is opened. What the rows do not hold (code checks, the
  files changed, the tree) comes from the done-condition's `evidence_opts/3`.
  """

  require Ash.Query

  alias AshAgent.Run.{Info, Journal}
  alias AshAgent.Sealed

  @records AshAcceptance.AgentRun.Records

  @doc "The default evidence (see the moduledoc), or `{:error, reason}`."
  @spec default(module(), Ash.Resource.record(), Ash.Resource.record(), map(), keyword()) ::
          {:ok, term()} | {:error, term()}
  def default(module, run, mission, output, opts) do
    records = @records

    if Code.ensure_loaded?(records) do
      resource = run.__struct__
      read = [tenant: opts[:tenant], authorize?: false]

      steps = rows!(Info.step(resource), run, [:parts], read)
      calls = [:args, :result, :rejection_details]
      invocations = rows!(Info.invocation(resource), run, calls, read)

      extra = module.evidence_opts(run, mission, opts)
      answer = (output || %{})["value"]

      # Reached by name at run time: this package does not depend on it.
      args = [
        run
        |> Map.from_struct()
        |> Map.merge(%{
          status: :completed,
          output: output,
          input: Journal.value(run, :input, read),
          variables: Journal.value(run, :variables, read)
        }),
        steps,
        invocations,
        Keyword.merge([answer: answer], extra)
      ]

      apply(records, :from_records, args)
    else
      {:error, "#{inspect(records)} is not loaded"}
    end
  end

  defp rows!(resource, run, content, read) do
    rows = resource |> Ash.Query.filter(run_id == ^run.id) |> Ash.read!(read)
    {:ok, rows} = Sealed.open(rows, resource, content, read)
    rows
  end
end
