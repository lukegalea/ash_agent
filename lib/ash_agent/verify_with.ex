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

  The recorder runs after the action, outside its transaction: a crash between the two
  leaves the result without its verdict, and it can never leave a verdict without its
  result. A host that needs the two committed together records inside its own action.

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
      is returned unchanged whether the route succeeds or not.

  The preparation never fails the action. A judge is advisory by default: a
  deterministic validation remains the safety gate.

  ## The entry

  A map with string keys: `id`, `version`, `question`, `verdict`, `low`, `reasons`,
  `cited`, `resource`, `action`, `lineage` (`AshAgent.Lineage.from_context/1`: the
  agent run that called the action, or `nil`), and `routed`/`flagged` when those ran.

  ## Telemetry

  `[:ash_agent, :verify_with, :verdict]` with measurement `duration` (native time
  units) and metadata `%{entry: entry, resource: resource, action: action}`.

  ## Host configuration

      config :ash_agent, AshAgent.VerifyWith,
        judge: MyApp.VerifyJudge,        # an AshAgent.VerifyWith.Judge; default AcceptanceJudge
        recorder: MyApp.VerifyRecorder   # an AshAgent.VerifyWith.Recorder; default none

  Both can also be given per action (`judge:`, `recorder:`, `judge_opts:`).
  """

  @verdicts ~w(met not_met review insufficient)

  @doc "The verdicts an entry may carry."
  @spec verdicts() :: [String.t()]
  def verdicts, do: @verdicts

  @doc "Whether `verdict` is low: anything but `met`."
  @spec low?(String.t()) :: boolean()
  def low?(verdict), do: verdict != "met"

  @doc false
  @spec config(atom()) :: term()
  def config(key), do: Application.get_env(:ash_agent, __MODULE__, []) |> Keyword.get(key)
end
