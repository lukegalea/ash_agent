# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Runtime do
  @moduledoc """
  How an agent run's step reaches a model. The host implements it and names it in the
  `run` section of its run resource (`AshAgent.Run`); the package never picks a model,
  a provider or a transport itself.

  A step makes one call to ash_ai's tool loop (`AshAi.ToolLoop.stream/2`). The loop's
  model and transport come from `loop_options/3`; the step adds the rest itself: the
  version's instructions as the system prompt, its toolset, the approval rule, the
  actor and tenant, and `max_iterations: 1`.
  """

  @doc """
  The tool loop options that choose the model and how it is called, for a step of
  `run` on `agent_version` (its `model_profile` names the host's profile):

    * `:model`: a model spec ReqLLM accepts;
    * `:req_llm`: the module the loop calls instead of `ReqLLM`, typically one that
      guards and records each call;
    * `:req_llm_opts`: options for it.

  `caller` names the call for the host's records: `"run:<run id>:<step seq>"`, the
  sequence number the step's first new message will take. A step repeated after its
  worker died uses the same name, so the host's record shows the repeated call.

  `{:error, reason}` when the profile cannot be used now (not configured, or not one an
  agent may run on): the step makes no call and is tried again when its lease expires.
  """
  @callback loop_options(
              agent_version :: Ash.Resource.record(),
              run :: Ash.Resource.record(),
              caller :: String.t()
            ) :: {:ok, keyword()} | {:error, term()}

  @doc """
  Runs `fun`, a whole step, in what the host keeps per request: a correlation id the
  run's audited writes share, a trace context. Optional; without it the step runs as it
  is.
  """
  @callback around_step(run :: Ash.Resource.record(), fun :: (-> result)) :: result
            when result: term()

  @doc """
  The conversation the model is about to see, before each model call of a step. Return
  `{:ok, messages}` to call the model with those (a host may fold old tool results, add a
  steering note), `{:fail, class, code, reason}` to fail the run now, before the call
  (`class` is one of `AshAgent.Invocation.failure_classes/0`, anything else counts as
  `:permanent`, and `code` becomes the run's `error_code`), or `{:park, blocked_on, reason}`
  to park it for a person, before the call: it waits on `blocked_on` (one of
  `AshAgent.Run.park_reasons/0`), with `reason` (a string, or an `AshAgent.Run.Park` that also
  says what kind of help it needs and on what evidence) as its `blocked_reason`, until a
  person resumes it (`AshAgent.Run`, "A parked run"). A park past the `run` section's
  `max_parks` fails the run as `:permanent` with `"park_limit"`.

  Optional; without it the model sees the run's conversation as the journal holds it.
  `AshAgent.Loop.prepare_messages/2` is a ready answer: it folds a long conversation,
  steers away from loops and stalls, and fails a run that cannot make progress.

  Nothing returned here is recorded on the run. A callback that raises, throws or exits,
  or answers with anything else (an empty list, something that is not a list of
  `ReqLLM.Message`s, a failure with no string code, a park on anything but a park reason or
  with neither a string reason nor a valid `AshAgent.Run.Park`), fails the run before the model call
  with `error_code` `prepare_messages_raised` or `prepare_messages_invalid`: a host that
  has the callback has its guards, and the model is never called with them skipped.
  """
  @callback prepare_messages(run :: Ash.Resource.record(), messages :: [ReqLLM.Message.t()]) ::
              {:ok, [ReqLLM.Message.t()]}
              | {:fail, class :: atom(), code :: String.t(), reason :: String.t()}
              | {:park, blocked_on :: atom(), reason :: String.t() | AshAgent.Run.Park.t()}

  @optional_callbacks around_step: 2, prepare_messages: 2
end
