# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Stepper do
  @moduledoc """
  One step of a run: claim, commit, call the model once, record under the fence.

    1. **Claim** (`claim/3`, its own transaction): only a run that has a step to take
       (`needs_step`) is claimed, and of two jobs for one run one claims; the other ends
       with `:skipped` before any model call. The claim may instead end the run
       (deadline, drift) or park it (limits, budget); see
       `AshAgent.Run.Changes.ClaimStep`.
    2. **Rebuild**: the executing actor afresh
       (`c:AshAgent.ExecutionIdentity.actor_for/1` with the run), the toolset
       (`AshAgent.Run.Toolset`) and the conversation (`AshAgent.Run.Journal`). A
       principal with no authority now fails the run as `:denied`, with `error_code`
       `"no_authority"` (followed by the host's reason when it is an atom). A
       conversation that can no longer be read (`AshAgent.Run.Journal.messages/2`: a
       host that seals it has erased it) fails the run as `:permanent`, with
       `"journal_unreadable"`, before any model call.
    3. **Tool results**: a model turn whose calls have no result yet gets them before
       any model call. A governed call's invocation is read by its key: a finished one
       gives its recorded result (its effect is never run again); one that refused
       itself at request time gives its code and each field's error, as JSON the model
       can act on; an open one makes the run wait; a missing one (the worker died
       before it was requested) is requested now, and the run waits. An in-loop read is
       run again, as the executing actor and with the context the loop gives its tools.
       Results are recorded as steps under the fence, each checked first against its
       target's declaration (`AshAgent.Run.ToolResult`).
    4. **Model call**, with no transaction open. The host's
       `c:AshAgent.Runtime.prepare_messages/2` answers first, and may fail the run or park
       it for a person (`AshAgent.Run`, "A parked run") before anything is held or called.
       What is left of the token budget is held for the call
       (`AshAgent.Run.Budget.reserve/2`); when nothing is, the run waits on its budget
       (`"token_budget"`) and no call is made. Then `AshAi.ToolLoop.stream/2` once
       (`max_iterations: 1`), with the host's model (`AshAgent.Runtime`), the version's
       instructions as the system prompt, and `AshAgent.Run.Toolset.approver/1` as the
       approval rule. Each message the loop emits is recorded as a step under the fence
       as it arrives, so a worker that dies mid-call loses only what was not yet emitted.
       When the instructions or tools changed since the last call (the
       `prompt_fingerprint` differs), the replayed turns' reasoning is left out, as
       `AshAi.Transcript` says it must be. However the call ends, it is settled
       (`AshAgent.Run.Budget.settle/3`, with the tokens its usage reports) before the
       step records anything that could start the next call. A run that is cancelled or
       taken over during its call is settled too: the rest of the answer is read for what
       it used, nothing more of it is recorded and no tool in it runs.
    5. **Record** (`record_step`, fenced): the loop stopped for governed calls: they are
       requested and the run waits on them. The loop ran reads and hit its iteration
       limit: the run is queued for its next step. The model answered: the answer is
       cast to the version's `output_type` (`AshAgent.Run.Output`) and completes the run,
       or, when it does not cast, the run gets a repair turn (up to `max_repairs`) and is
       queued, and past that fails as `:rejected` with `"output_uncastable"`. A turn with no
       text and no tool call is not an answer to repair: the call is made again on the same
       repair budget (the last retry with a note saying what was wrong), emitting
       `[:ash_agent, :run, :empty_turn]`, and past the budget the run fails as `:rejected`
       with `"empty_turn"`. A run under
       a mission is not done when its answer casts: its done-condition decides
       (`AshAgent.Mission.DoneCondition`), after one self-check turn when the host gives
       one. A done-condition that ended the step on three answers in a row is not tried
       again: a person decides on the last answer, and no model call is made.

  ## A child run

  On a resource that delegates (`AshAgent.Delegation`), the step of a run another run started
  differs in four ways. It offers only the tools the child was started with. A tool call past
  the last it was given is refused where it is made, and the model reads that. When nothing is
  left of its token budget the run fails as `:budget` instead of waiting. And its answer is a
  report (`AshAgent.Delegation.Report`), whatever its version's `output_type`: its first answer
  is followed by one turn that asks it to check its work and report, and only a report that
  reads completes it. In the run that delegated, a `delegate` call that did not succeed is
  answered with how the child ended, and a child that took in something from outside taints it.

  A model call that fails, or a profile the host cannot use now, records nothing more:
  the run stays `running` until its lease expires and `recover` queues it again. A
  record refused because the lease moved on ends the step as `:superseded`, having
  changed nothing. A record refused for any other reason is logged in full and fails
  the run with its error's class; an error no class names is recorded as
  `"error: <kind>"` (the innermost exception's module, and a database error's SQLSTATE
  condition), never with its message.

  Every function returns `{:ok, outcome}` with `outcome` one of `outcomes/0`.
  `opts` carry the actor and tenant the run's rows are read and written with: the
  machinery's.
  """

  require Ash.Query
  require Logger

  alias AshAgent.AgentVersion.Definition
  alias AshAgent.Delegation.{Child, Report}
  alias AshAgent.Invocation.Failure
  alias AshAgent.Mission.{Authority, NamedCondition, Scope, Verdict}
  alias AshAgent.Run.{Budget, Info, Journal, Output, Park, ToolResult, Toolset}
  alias AshAgent.Sealed

  @outcomes [
    :completed,
    :waiting,
    :queued,
    :failed,
    :cancelled,
    :skipped,
    :superseded,
    :interrupted
  ]

  @final_invocation [:succeeded, :failed, :rejected, :stale, :cancelled]

  @type outcome ::
          :completed
          | :waiting
          | :queued
          | :failed
          | :cancelled
          | :skipped
          | :superseded
          | :interrupted

  @doc "Every outcome `step/3` can return."
  @spec outcomes() :: [outcome()]
  def outcomes, do: @outcomes

  @doc "The key of the invocation for a tool call: `run:<run id>:<step seq>:<tool call id>`."
  @spec invocation_key(Ash.Resource.record(), integer(), String.t()) :: String.t()
  def invocation_key(run, step_seq, tool_call_id), do: "run:#{run.id}:#{step_seq}:#{tool_call_id}"

  @doc "Takes one step of the run with id `id`, if it has one to take. The `step` action's job."
  @spec step(Ash.Resource.t(), Ash.UUID.t(), keyword()) :: {:ok, outcome()} | {:error, term()}
  def step(resource, id, opts), do: step(resource, id, opts, Child.attempts())

  defp step(resource, id, opts, attempts) do
    case due(resource, id, opts) do
      {:ok, nil} ->
        {:ok, :skipped}

      {:ok, run} ->
        case claim(run, opts) do
          {:ok, %{status: :running} = claimed} ->
            around(claimed, fn -> traced(claimed, opts) end)

          {:ok, %{status: status}} ->
            {:ok, status}

          # A claim that ends a child also writes the run above it, so it can lose to a write
          # that left the child's own step to take.
          {:error, :not_claimable} ->
            if attempts > 1 and Child.child?(run),
              do: step(resource, id, opts, attempts - 1),
              else: {:ok, :skipped}

          {:error, error} ->
            {:error, error}
        end

      {:error, error} ->
        {:error, error}
    end
  end

  @doc "The run with id `id` when it has a step to take now (`needs_step`), else nil."
  @spec due(Ash.Resource.t(), Ash.UUID.t(), keyword()) ::
          {:ok, Ash.Resource.record() | nil} | {:error, term()}
  def due(resource, id, opts) do
    resource
    |> Ash.Query.filter(id == ^id and needs_step == true)
    |> Ash.read_one(opts)
  end

  @doc """
  Claims `run` for one step. `claim_opts` may set `:lease_for` in milliseconds.
  `{:error, :not_claimable}` when another claim took it first, or it waits on what only
  its host can lift.
  """
  @spec claim(Ash.Resource.record(), keyword(), keyword()) ::
          {:ok, Ash.Resource.record()} | {:error, :not_claimable | term()}
  def claim(run, opts, claim_opts \\ []) do
    run
    |> Ash.Changeset.for_update(
      :claim_step,
      Map.new(Keyword.take(claim_opts, [:lease_for])),
      opts
    )
    |> Ash.update()
    |> case do
      {:ok, claimed} -> {:ok, claimed}
      {:error, error} -> if lost?(error), do: {:error, :not_claimable}, else: {:error, error}
    end
  end

  @doc "Takes the step of a run this worker claimed."
  @spec run_claimed(Ash.Resource.record(), keyword()) :: {:ok, outcome()} | {:error, term()}
  def run_claimed(run, opts) do
    version = run.__metadata__[:agent_version] || version!(run, opts)

    case Info.execution_identity(run.__struct__).actor_for(run) do
      {:ok, actor} ->
        toolset = version |> Toolset.build(actor, opts[:tenant]) |> Child.narrow(run)

        with {:ok, steps} <- Journal.steps(run, opts) do
          case Journal.messages(Journal.value(run, :input, opts), steps) do
            {:ok, messages} -> results(run, version, toolset, actor, messages, steps, opts)
            :unreadable -> fail(run, :permanent, "journal_unreadable", opts)
          end
        end

      {:error, reason} ->
        fail(run, :denied, no_authority(reason), opts)
    end
  end

  # --- tool results --------------------------------------------------------

  defp results(run, version, toolset, actor, messages, steps, opts) do
    seqs = Journal.call_seqs(steps)

    settled =
      messages
      |> AshAi.ToolLoop.pending_tool_calls()
      |> Enum.reduce(
        %{
          results: [],
          invoke: [],
          open?: false,
          tainted?: false,
          sent: Toolset.sent(messages),
          spent: Child.calls_past_limit(run, messages)
        },
        fn call, acc -> settle(call, acc, run, toolset, actor, seqs, opts) end
      )

    result_steps = Enum.map(settled.results, &Journal.step(&1, nil))
    taint = if settled.tainted?, do: %{tainted: true}, else: %{}

    cond do
      settled.invoke != [] or settled.open? ->
        record(
          run,
          Map.merge(taint, %{
            steps: result_steps,
            invocations: settled.invoke,
            outcome: :waiting,
            blocked_on: :tools
          }),
          opts
        )

      settled.results == [] ->
        call_model(run, version, toolset, actor, messages, opts)

      true ->
        case record_step(run, Map.merge(taint, %{steps: result_steps, outcome: :running}), opts) do
          {:ok, run} ->
            call_model(run, version, toolset, actor, messages ++ settled.results, opts)

          {:stop, result} ->
            result
        end
    end
  end

  # The call's id is stored as the journal and the invocation keep it (`AshAgent.Storable`),
  # so a NUL in it reads back as the same id on every path.
  defp settle(call, acc, run, toolset, actor, seqs, opts) do
    id = AshAgent.Storable.mark(call.id)

    case Toolset.lookup(toolset, call.name) do
      %{in_loop?: true} = tool ->
        call = %{call | arguments: Map.get(acc.sent, call.id, call.arguments)}

        cond do
          call.id in acc.spent ->
            add_result(acc, id, Child.no_calls_left())

          # The run ends once its results are recorded (`call_model/6`).
          not match?({:ok, _scope}, Authority.scope(run, opts)) ->
            add_result(acc, id, Jason.encode!(%{error: "not run: mission_not_approved"}))

          true ->
            add_result(acc, id, Toolset.run_read(tool, call, tool_context(run, actor, opts)))
        end

      %{in_loop?: false} = tool ->
        seq = Map.get(seqs, id)

        case invocation(run, invocation_key(run, seq, id), opts) do
          nil ->
            case if(call.id in acc.spent, do: :spent, else: request_args(tool, call, acc)) do
              :spent ->
                add_result(acc, id, Child.no_calls_left())

              {:ok, args} ->
                %{acc | invoke: acc.invoke ++ [request(tool, call, seq, args)]}

              # Arguments that cannot be read are answered like a call to a tool the step
              # did not offer: the model reads why, and the run goes on. Requesting them
              # would write an invocation whose `args` is not a map, and the whole step's
              # write would be refused.
              {:error, messages} ->
                add_result(acc, id, Toolset.refusal(messages))
            end

          %{status: status} = row when status in @final_invocation ->
            {content, tainted?} = recorded_answer(run, row, tool, actor, opts)
            acc = add_result(acc, id, content)
            if tainted?, do: %{acc | tainted?: true}, else: acc

          _open ->
            %{acc | open?: true}
        end

      nil ->
        add_result(acc, id, Jason.encode!(%{error: "this tool is not offered"}))
    end
  end

  defp request_args(tool, call, acc),
    do: Toolset.request_args(tool, Map.get(acc.sent, call.id, call.arguments))

  defp add_result(acc, call_id, content),
    do: %{acc | results: acc.results ++ [Journal.tool_result(call_id, content)]}

  @doc false
  # The answer to `tool`'s call that the finished invocation `row` gives, as a step gives it
  # (`content/4`, or the report of the run a `delegate` call started), and whether it brings
  # outside content into the conversation. `AshAgent.Run.Changes.Continue` answers the calls an
  # ended run never read with it.
  @spec recorded_answer(Ash.Resource.record(), Ash.Resource.record(), map(), term(), keyword()) ::
          {String.t(), boolean()}
  def recorded_answer(run, row, tool, actor, opts) do
    case Child.outcome(run, row, opts) do
      nil -> {content(row, tool, tool_context(run, actor, opts), opts), tainting?(row)}
      {envelope, tainted?} -> {Jason.encode!(envelope), tainted?}
    end
  end

  @doc false
  # The invocation a run's call made, when there is one: `nil` for a call made in the loop.
  @spec call_invocation(Ash.Resource.record(), integer() | nil, String.t(), keyword()) ::
          Ash.Resource.record() | nil
  def call_invocation(run, seq, tool_call_id, opts),
    do: invocation(run, invocation_key(run, seq, tool_call_id), opts)

  @doc false
  @spec final_invocation?(Ash.Resource.record() | nil) :: boolean()
  def final_invocation?(%{status: status}), do: status in @final_invocation
  def final_invocation?(_row), do: false

  # A call that succeeded and may reach outside brought outside content into the
  # conversation. An effects declaration that says nothing is read as open-world.
  defp tainting?(%{status: :succeeded, effects: effects}),
    do: (effects || %{})["open_world"] != false

  defp tainting?(_row), do: false

  # The governed calls a step stopped at: those to request, and the answers for those
  # whose arguments cannot be read (`Toolset.request_args/2`).
  defp requests(calls, toolset, seq, messages) do
    sent = Toolset.sent(messages)

    Enum.reduce(calls, {[], []}, fn call, {invoke, answers} ->
      tool = Toolset.lookup(toolset, call.name)

      case Toolset.request_args(tool, Map.get(sent, call.id, call.arguments)) do
        {:ok, args} ->
          {invoke ++ [request(tool, call, seq, args)], answers}

        {:error, messages} ->
          {invoke, answers ++ [Journal.tool_result(call.id, Toolset.refusal(messages))]}
      end
    end)
  end

  defp request(tool, call, seq, args) do
    %{
      tool_call_id: AshAgent.Storable.mark(call.id),
      step_seq: seq,
      target: tool.target,
      args: args
    }
  end

  defp invocation(run, key, opts) do
    run.__struct__
    |> Info.invocation()
    |> Ash.Query.filter(invocation_key == ^key)
    |> Ash.read_one!(tenant: opts[:tenant], authorize?: false)
  end

  # What a finished invocation tells the model: the record it touched or the value it
  # returned, or that it did not run and why. A row that was refused with a reason in words
  # (its own pre-check, or a business rule of its target) says what would fix it — its code
  # and each error — read as the host seals it (`Journal.value/3`), like a result. Every other
  # refusal keeps its one-line reason.
  # A result is checked against the target's declaration (`AshAgent.Run.ToolResult`) as it is
  # answered; the answer is what the step journals, so it is checked once.
  defp content(%{status: :succeeded} = row, tool, context, opts) do
    content = Jason.encode!(Journal.value(row, :result, opts) || %{})

    case ToolResult.screen(tool, Journal.value(row, :args, opts), content, context) do
      {:ok, content} -> content
      {:error, withheld} -> withheld
    end
  end

  defp content(row, _tool, _context, opts), do: content(row, opts)

  defp content(%{status: status} = row, opts) when status in [:rejected, :failed] do
    case Journal.value(row, :rejection_details, opts) do
      %{"errors" => errors} when is_list(errors) ->
        Jason.encode!(%{error: "not run: #{status}", code: row.error_code, errors: errors})

      _refused_elsewhere ->
        not_run(row)
    end
  end

  defp content(row, _opts), do: not_run(row)

  defp not_run(row) do
    reason = Enum.join(Enum.reject([row.status, row.error_code], &is_nil/1), ": ")
    Jason.encode!(%{error: "not run: #{reason}"})
  end

  # --- model call ----------------------------------------------------------

  # What the mission's approval says now, asked again before every model call: the results of
  # calls that were already out are on the journal by here, and a run whose mission is over
  # does nothing more.
  defp call_model(run, version, toolset, actor, messages, opts) do
    case Authority.scope(run, opts) do
      {:ok, scope} ->
        case undecided(run, version, messages) do
          {:ok, output, count} ->
            unfinished(run, version, output, count, opts)

          nil ->
            toolset = Toolset.filter(toolset, &Scope.allows?(scope, run.__struct__, &1.resolved))
            ask_model(run, version, toolset, actor, messages, opts)
        end

      {:error, :mission_not_approved} ->
        fail(run, :denied, "mission_not_approved", opts)

      {:error, error} ->
        {:error, error}
    end
  end

  # An answer is journaled before the done-condition is asked about it, and whatever becomes of
  # the check adds a turn after the answer or ends the step's work. So answers with nothing after
  # them are those whose step ended in the check: its process was killed, or the check outlived
  # its lease. `recover` queues the run again each time, and the model is asked again. After
  # `@max_unfinished` of them a person decides on the last, and the model is not asked.
  @max_unfinished 3

  defp undecided(%{mission_id: nil}, _version, _messages), do: nil

  defp undecided(_run, version, messages) do
    answers =
      messages
      |> Enum.reverse()
      |> Enum.take_while(&(&1.role == :assistant and &1.tool_calls in [nil, []]))
      |> Enum.map(&answer_text/1)
      |> Enum.reject(&blank?/1)

    # More than `@max_unfinished` on a journal written before there was a limit.
    count = length(answers)

    with true <- count >= @max_unfinished,
         {:ok, output} <- Output.cast(hd(answers), version.output_type) do
      {:ok, output, count}
    else
      _ask_the_model -> nil
    end
  end

  defp answer_text(%{content: parts}),
    do: for(%{type: :text, text: text} <- parts || [], into: "", do: text || "")

  defp unfinished(run, version, output, count, opts) do
    reason =
      "the done-condition was started on #{count} answers and finished on none: " <>
        "its process was ended, or it took longer than its lease"

    verdict = unchecked(run, reason)

    verdict =
      case mission(run, opts) do
        {:ok, mission} -> decided_by(verdict, mission |> done_condition(run) |> elem(0))
        {:error, _unreadable} -> verdict
      end

    route(run, version, output, verdict, %{}, opts)
  end

  # A host that seals the variables reads them as something else once their key is gone.
  defp ask_model(run, version, toolset, actor, messages, opts) do
    case Journal.value(run, :variables, opts) do
      %{} = variables when not is_struct(variables) ->
        ask_model(run, version, variables, toolset, actor, messages, opts)

      _unreadable ->
        fail(run, :permanent, "journal_unreadable", opts)
    end
  end

  defp ask_model(run, version, variables, toolset, actor, messages, opts) do
    runtime = Info.runtime(run.__struct__)
    caller = "run:#{run.id}:#{run.step_seq + 1}"

    case runtime.loop_options(version, run, caller) do
      {:ok, loop_opts} ->
        instructions = Definition.render(version.instructions, variables)
        fingerprint = AshAi.Transcript.fingerprint(instructions, toolset.tools)

        messages =
          if run.prompt_fingerprint in [nil, fingerprint],
            do: messages,
            else: AshAi.Transcript.strip_reasoning(messages)

        loop_opts =
          Keyword.merge(loop_opts,
            tools: false,
            extra_tools: toolset.extra_tools,
            system_prompt: fn _opts -> instructions end,
            approve_tool_call: toolset |> Toolset.approver() |> Child.limited(run, messages),
            max_iterations: 1,
            actor: actor,
            tenant: opts[:tenant],
            context: tool_context(run, actor, opts).context
          )

        case prepare_messages(runtime, run, messages) do
          {:ok, messages} ->
            reserved(run, opts, fn run ->
              stream(run, version, toolset, messages, loop_opts, fingerprint, opts)
            end)

          {:fail, class, code, reason} ->
            Logger.warning(
              "agent run #{run.id}: failed before the model call: #{code}#{shown(run, reason)}"
            )

            :telemetry.execute([:ash_agent, :run, :fail_fast], %{count: 1}, %{
              run_id: run.id,
              class: class,
              code: code,
              reason: said(run, reason)
            })

            class = if class in AshAgent.Invocation.failure_classes(), do: class, else: :permanent
            fail(run, class, code, opts)

          {:park, blocked_on, park} ->
            park(run, blocked_on, park, opts)
        end

      {:error, reason} ->
        Logger.warning(
          "agent run #{run.id}: no model to call: " <> Sealed.error(reason, run.__struct__)
        )

        {:ok, :interrupted}
    end
  end

  # The host's last word on what the model sees (`c:AshAgent.Runtime.prepare_messages/2`),
  # before the budget is held for the call. A host that has the callback has its guards:
  # a callback that raises, or answers with something that is not a conversation, fails the
  # run before the model call (never calls on with the guards skipped).
  defp prepare_messages(runtime, run, messages) do
    if exported?(runtime, :prepare_messages, 2) do
      try do
        runtime.prepare_messages(run, messages) |> prepared()
      catch
        kind, reason ->
          # The kind and the stack, not the message: it can quote the conversation.
          Logger.error(
            "agent run #{run.id}: prepare_messages #{kind}: #{error_kind(kind, reason)}\n" <>
              Sealed.stack(__STACKTRACE__)
          )

          {:fail, :permanent, "prepare_messages_raised", "prepare_messages #{kind}"}
      end
    else
      {:ok, messages}
    end
  end

  defp error_kind(:error, %{__struct__: module}), do: inspect(module)
  defp error_kind(_kind, _reason), do: "(not an exception)"

  defp prepared({:ok, [_ | _] = prepared} = answer) do
    if Enum.all?(prepared, &match?(%ReqLLM.Message{}, &1)),
      do: answer,
      else: invalid_prepared()
  end

  defp prepared({:fail, class, code, reason}) when is_atom(class) and is_binary(code),
    do: {:fail, class, code, if(is_binary(reason), do: reason, else: inspect(reason))}

  defp prepared({:park, blocked_on, reason}) do
    with true <- blocked_on in AshAgent.Run.park_reasons(),
         {:ok, park} <- parked(reason) do
      {:park, blocked_on, park}
    else
      _invalid -> invalid_prepared()
    end
  end

  defp prepared(_other), do: invalid_prepared()

  # A string says why and no more: what kind of help it needs, and its evidence, are nil.
  defp parked(reason) when is_binary(reason),
    do: {:ok, %{kind: nil, detail: reason |> Park.storable() |> Park.clip(), evidence: nil}}

  defp parked(%Park{} = park), do: Park.new(park)
  defp parked(_other), do: :error

  defp invalid_prepared,
    do:
      {:fail, :permanent, "prepare_messages_invalid",
       "prepare_messages did not answer {:ok, messages}, {:fail, class, code, reason} " <>
         "or {:park, blocked_on, reason} with a string or a valid AshAgent.Run.Park"}

  # The host parks the run for a person, before the call: nothing is held or in flight. The
  # run waits on `blocked_on` until a person resumes it, up to the `run` section's
  # `max_parks`; past that, and for a child (whose run above waits on it), it fails.
  defp park(run, blocked_on, %{kind: kind, detail: reason, evidence: evidence}, opts) do
    max = Info.max_parks(run.__struct__)
    result = parked(run, blocked_on, kind, reason, evidence, max, opts)

    # Announce only what was written: `record/3` answers `{:ok, :superseded}` when the lease
    # moved on, and then nothing was parked.
    case result do
      {:ok, status} when status in [:waiting, :failed] ->
        :telemetry.execute([:ash_agent, :run, :park], %{count: 1}, %{
          run_id: run.id,
          blocked_on: blocked_on,
          kind: kind,
          reason: said(run, reason),
          parks: run.park_count,
          max_parks: max
        })

      _other ->
        :ok
    end

    result
  end

  # The host's reason, for the log and for telemetry: not where the host seals what the run
  # keeps of it.
  defp said(run, reason), do: Sealed.unless_sealed(reason, run.__struct__, [:blocked_reason])
  defp shown(run, reason), do: if(text = said(run, reason), do: " (#{text})", else: "")

  # Writes first (`fail/4` and `record/3` both record before they answer), and answers with
  # what the run became.
  defp parked(run, blocked_on, kind, reason, evidence, max, opts) do
    cond do
      Child.child?(run) ->
        Logger.warning(
          "agent run #{run.id}: a child cannot be parked: #{blocked_on}#{shown(run, reason)}"
        )

        fail(run, :permanent, "park_in_child", opts)

      run.park_count >= max ->
        Logger.warning(
          "agent run #{run.id}: parked #{run.park_count} of #{max} times, failed: " <>
            "#{blocked_on}#{shown(run, reason)}"
        )

        # The run keeps what it kept meeting.
        input = %{outcome: :failed, failure_class: :permanent, error_code: "park_limit"}
        record(run, Map.put(input, :blocked_reason, reason), opts)

      true ->
        Logger.info(
          "agent run #{run.id}: parked for a person: #{blocked_on}#{shown(run, reason)}"
        )

        record(
          run,
          %{
            outcome: :waiting,
            blocked_on: blocked_on,
            blocked_reason: reason,
            park_kind: kind,
            park_evidence: evidence,
            parks: 1
          },
          opts
        )
    end
  end

  # The call is made only once what is left of the budget is held for it.
  defp reserved(run, opts, call) do
    case Budget.reserve(run, opts) do
      {:ok, run} ->
        call.(run)

      {:error, :exhausted} ->
        if Child.child?(run),
          do: fail(run, :budget, "token_budget", opts),
          else:
            record(
              run,
              %{outcome: :waiting, blocked_on: :budget, error_code: "token_budget"},
              opts
            )

      {:error, :superseded} ->
        {:ok, :superseded}

      {:error, :contended} ->
        Logger.warning("agent run #{run.id}: its budget kept changing; tried again later")
        {:ok, :interrupted}

      {:error, error} ->
        {:error, error}
    end
  end

  # Whatever became of the call, it is settled before anything that could start the
  # next one is recorded, and what follows is recorded on the run as settled: a host may
  # lock every write to the row.
  defp stream(run, version, toolset, messages, loop_opts, fingerprint, opts) do
    # Raised when a record is refused: what is left of the answer is read for its usage, and
    # the loop is not to run the tools it names.
    over = :atomics.new(1, [])
    approve = loop_opts[:approve_tool_call]

    loop_opts =
      Keyword.put(loop_opts, :approve_tool_call, fn call, context ->
        if :atomics.get(over, 1) == 0,
          do: approve.(call, context),
          else: {:deny, "the run has moved on"}
      end)

    acc = %{run: run, error: nil, limit?: false, turn_seq: nil, over: over, stopped: nil}

    case consume(acc, messages, loop_opts, fingerprint, opts) do
      {:done, result, %{stopped: {:stop, stopped}} = acc} ->
        Budget.settle(acc.run, used(result.usage), opts)
        stopped

      {:done, result, acc} ->
        used = used(result.usage)

        settled =
          acc.run |> Budget.settle(used, opts) |> Ash.Resource.put_metadata(:call_used, used)

        # Settling reads the run again when another write got in first, and that write may
        # have cancelled it or given its lease to another worker. What the call used is
        # charged either way; the rest is no longer this worker's to record.
        if held?(settled, acc.run),
          do: finish(%{acc | run: settled}, result, version, toolset, fingerprint, opts),
          else: {:ok, :superseded}

      # It ended with no word of what it used.
      {:interrupted, acc} ->
        Budget.settle(acc.run, used(nil), opts)

        case acc.stopped do
          {:stop, stopped} -> stopped
          nil -> {:ok, :interrupted}
        end
    end
  end

  defp consume(acc, messages, loop_opts, fingerprint, opts) do
    messages
    |> AshAi.ToolLoop.stream(loop_opts)
    |> Enum.reduce_while(acc, fn
      {:message, message}, %{stopped: nil} = acc ->
        input = %{steps: [Journal.step(message, fingerprint)], outcome: :running}

        case record_step(acc.run, Map.merge(input, turn_counts(message)), opts) do
          {:ok, run} ->
            seq = if message.role == :assistant, do: run.step_seq, else: acc.turn_seq
            {:cont, %{acc | run: run, turn_seq: seq}}

          {:stop, _result} = stop ->
            :atomics.put(acc.over, 1, 1)
            {:cont, %{acc | stopped: stop}}
        end

      {:error, :max_iterations_reached}, acc ->
        {:cont, %{acc | limit?: true}}

      {:error, reason}, acc ->
        {:cont, %{acc | error: reason}}

      {:done, result}, acc ->
        {:halt, {:done, result, acc}}

      _event, acc ->
        {:cont, acc}
    end)
    |> case do
      {:done, _result, _acc} = done -> done
      %{} = acc -> {:interrupted, acc}
    end
  rescue
    error ->
      Logger.error(
        "agent run #{acc.run.id}: model call raised: " <>
          Sealed.error(error, acc.run.__struct__, __STACKTRACE__)
      )

      {:interrupted, acc}
  end

  # A turn is counted in the write that journals it, so a worker that dies between the two
  # cannot leave a turn the run made and never counted.
  defp turn_counts(%{role: :assistant} = message),
    do: %{model_calls: 1, tool_calls: length(message.tool_calls || [])}

  defp turn_counts(_result), do: %{}

  defp finish(%{error: error}, _result, _version, _toolset, _fingerprint, _opts)
       when not is_nil(error) do
    {:ok, :interrupted}
  end

  defp finish(acc, result, version, toolset, fingerprint, opts) do
    counts = %{
      # Counted with the turn, when the model's answer had anything in it to journal.
      model_calls: if(acc.turn_seq, do: 0, else: 1),
      tool_calls: 0,
      prompt_fingerprint: fingerprint
    }

    cond do
      result.status == :awaiting_approval ->
        {calls, answers} =
          requests(result.pending_approvals, toolset, acc.turn_seq, result.messages)

        steps = Enum.map(answers, &Journal.step(&1, nil))

        # A call whose arguments cannot be read is answered in the same write that records
        # the others' invocations (`results/7` does the same). With nothing left to wait
        # for, the run goes straight back to the model, which reads why.
        outcome =
          if calls == [],
            do: %{outcome: :queued},
            else: %{invocations: calls, outcome: :waiting, blocked_on: :tools}

        record(acc.run, counts |> Map.put(:steps, steps) |> Map.merge(outcome), opts)

      acc.limit? ->
        record(acc.run, Map.put(counts, :outcome, :queued), opts)

      result.status == :complete ->
        answer(acc.run, version, result.final_text, counts, opts)

      true ->
        {:ok, :interrupted}
    end
  end

  defp answer(run, version, text, counts, opts) do
    if Child.child?(run) do
      report(run, version, text, counts, opts)
    else
      case Output.cast(text, version.output_type) do
        {:ok, output} ->
          done(run, version, output, counts, opts)

        {:error, reason} ->
          uncastable(run, version, text, reason, counts, opts)
      end
    end
  end

  # A child's first answer, whatever it is, gets the turn that asks for its report. After that
  # turn its answer is the report, or is repaired like any answer that does not cast.
  defp report(run, version, text, counts, opts) do
    with {:ok, citable} <- Child.citable(run, opts) do
      if run.self_checked? do
        case Report.read(text, Enum.map(citable, &elem(&1, 0)), run.id) do
          {:ok, output} ->
            record(run, Map.merge(counts, %{outcome: :completed, output: output}), opts)

          {:error, reason} ->
            version = %{version | output_type: "report"}
            uncastable(run, version, text, reason, counts, opts)
        end
      else
        steps = [Journal.user_step(Report.prompt(citable))]
        check = %{steps: steps, outcome: :queued, self_checked: true}
        record(run, Map.merge(counts, check), opts)
      end
    end
  end

  # An answer that does not cast. Its repair is a turn the model is asked to answer again
  # in, up to the version's `max_repairs`. A turn with no text and no tool call is not an
  # answer to repair, though: whatever the model was making, it was not an answer, and a
  # request to "answer again with only the answer" tells a model that is still calling tools
  # to stop. It is called again, on the same budget, and the last retry says what was wrong.
  defp uncastable(run, version, text, reason, counts, opts) do
    max = max_repairs(version)
    empty? = blank?(text)

    cond do
      run.repair_count >= max ->
        code = if empty?, do: "empty_turn", else: "output_uncastable"
        if empty?, do: empty_turn_event(run, :failed, run.repair_count)
        input = Map.merge(counts, %{outcome: :failed, failure_class: :rejected, error_code: code})
        record(run, input, opts)

      empty? ->
        {action, steps} =
          if run.repair_count + 1 >= max,
            do: {:nudge, [Journal.user_step(empty_turn_prompt())]},
            else: {:retry, []}

        empty_turn_event(run, action, run.repair_count + 1)
        input = Map.merge(counts, %{outcome: :queued, repairs: 1})
        record(run, if(steps == [], do: input, else: Map.put(input, :steps, steps)), opts)

      true ->
        repair = Journal.user_step(Output.repair_prompt(reason, version.output_type))
        record(run, Map.merge(counts, %{steps: [repair], outcome: :queued, repairs: 1}), opts)
    end
  end

  defp blank?(text), do: text |> to_string() |> String.trim() == ""

  defp empty_turn_prompt,
    do:
      "Your last turn had no content: no tool call and no text. Continue the task by calling " <>
        "a tool, or, if you are finished, give your final answer as text."

  # Emitted when the step decides what to do with the turn, just before it is recorded (as
  # `[:ash_agent, :run, :fail_fast]` is): `:retry` (called again unchanged), `:nudge` (called
  # again with the note) or `:failed`. `repairs` is the run's repair count after the turn.
  defp empty_turn_event(run, action, repairs) do
    :telemetry.execute(
      [:ash_agent, :run, :empty_turn],
      %{count: 1, output_tokens: run.__metadata__.call_used.output_tokens},
      %{run_id: run.id, action: action, repairs: repairs}
    )
  end

  # --- done ----------------------------------------------------------------

  # A run with no mission is done when its answer casts. A run under a mission gets its
  # self-check turn first, when the host gives one, then its done-condition's verdict
  # routes it (`AshAgent.Mission.DoneCondition`), recorded in the same write that moves it.
  defp done(%{mission_id: nil} = run, _version, output, counts, opts),
    do: record(run, Map.merge(counts, %{outcome: :completed, output: output}), opts)

  defp done(run, version, output, counts, opts) do
    case mission(run, opts) do
      {:ok, mission} ->
        {recorded, condition} = done_condition(mission, run)

        with {:ok, condition} <- condition,
             {:ok, nil} <- guarded(fn -> self_check(condition, run, mission) end),
             {:ok, lease_for} <- guarded(fn -> lease_for(condition, run, mission) end),
             {:ok, lease_for} <- usable_lease(lease_for),
             {:renewed, run} <- renew(run, lease_for, opts) do
          verdict = bound_verdict(condition, run, mission, output, counts, opts)
          route(run, version, output, decided_by(verdict, recorded), counts, opts)
        else
          {:ok, prompt} ->
            step = Journal.user_step(prompt)
            self_check = %{steps: [step], outcome: :queued, self_checked: true}
            record(run, Map.merge(counts, self_check), opts)

          {:lost, result} ->
            result

          {:error, reason} ->
            verdict = run |> unchecked(reason) |> decided_by(recorded)
            route(run, version, output, verdict, counts, opts)
        end

      {:error, reason} ->
        verdict = unchecked(run, "the run's mission cannot be read: #{inspect(reason)}")
        route(run, version, output, verdict, counts, opts)
    end
  end

  # The mission's own done-condition when it names one (`AshAgent.Mission.NamedCondition`),
  # else the run resource's (`run` section, `AshAgent.Run.Info.done_condition/1`): what the
  # verdict records of it, and the module or why the name stands for none.
  defp done_condition(mission, run) do
    case Map.get(mission, :done_condition) do
      nil ->
        module = Info.done_condition(run.__struct__)
        {%{"name" => NamedCondition.shown(module), "from" => "run"}, {:ok, module}}

      name ->
        {%{"name" => NamedCondition.shown(name), "from" => "mission"},
         NamedCondition.resolve(mission.__struct__, name)}
    end
  end

  defp decided_by(verdict, recorded), do: Map.put(verdict, "done_condition", recorded)

  # A callback of the host's done-condition asked before its check. One that does not return
  # is no verdict, so a person decides; the step does not end with it.
  defp guarded(fun) do
    {:ok, fun.()}
  rescue
    error -> {:error, "the done-condition raised: #{AshAgent.Storable.raised(error)}"}
  catch
    kind, _value -> {:error, not_returned(kind)}
  end

  defp not_returned(:exit), do: "the done-condition exited"
  defp not_returned(:throw), do: "the done-condition threw a value"

  defp mission(run, opts) do
    case Info.mission(run.__struct__) do
      nil ->
        {:error, :no_mission_resource}

      resource ->
        case Ash.get(resource, run.mission_id,
               tenant: opts[:tenant],
               authorize?: false,
               not_found_error?: false
             ) do
          {:ok, nil} -> {:error, :not_found}
          other -> other
        end
    end
  end

  defp self_check(_condition, %{self_checked?: true}, _mission), do: nil

  defp self_check(condition, run, mission) do
    if exported?(condition, :self_check_prompt, 2) do
      case condition.self_check_prompt(run, mission) do
        prompt when is_binary(prompt) and prompt != "" -> prompt
        _none -> nil
      end
    end
  end

  defp lease_for(condition, run, mission) do
    if exported?(condition, :lease_for, 2),
      do: condition.lease_for(run, mission),
      else: AshAgent.Mission.DoneCondition.default_lease_for()
  end

  # A lease the run's row cannot take would fail the step's write, and the run with it. What
  # was returned is not quoted: it is the host's.
  defp usable_lease(nil), do: {:ok, AshAgent.Mission.DoneCondition.default_lease_for()}

  defp usable_lease(ms) do
    max = AshAgent.Mission.DoneCondition.max_lease_for()

    if is_integer(ms) and ms in 0..max//1,
      do: {:ok, ms},
      else:
        {:error,
         "the done-condition's lease_for/2 returned no whole number of milliseconds from 0 to #{max}"}
  end

  # The done-condition gets a lease of its own (`c:AshAgent.Mission.DoneCondition.lease_for/2`),
  # renewed from now under the same epoch through `record_step`, so checks slower than what
  # was left of the claimed lease are not taken over by `recover`. A lease already lost ends
  # the step as `:superseded` before any check runs.
  defp renew(run, lease_for, opts) do
    # Tagged apart from the step's own results: a lost lease stops with `{:ok, :superseded}`,
    # which must not read as a renewed run.
    case record_step(run, %{outcome: :running, lease_for: lease_for}, opts) do
      {:ok, renewed} -> {:renewed, renewed}
      {:stop, result} -> {:lost, result}
    end
  end

  # A module is loaded on first use, so a callback check must load it first: in a fresh VM
  # `function_exported?/3` is false for a module nothing has called yet.
  defp exported?(module, function, arity),
    do: Code.ensure_loaded?(module) and function_exported?(module, function, arity)

  # A run is judged against the goal that was approved when it started. A mission revised or
  # retired since decides nothing: a person does. The done-condition sees the run with this
  # step's model call and tool calls counted, as its evidence must.
  defp bound_verdict(condition, run, mission, output, counts, opts) do
    if Authority.holds?(mission, run),
      do: verdict(condition, counted(run, counts), mission, output, opts),
      else:
        unchecked(run, "the mission's approval no longer holds: it changed after the run started")
  end

  defp counted(run, counts) do
    %{
      run
      | step_count: run.step_count + counts.model_calls
    }
  end

  # The done-condition's verdict; one that cannot be had is `insufficient`, never a pass.
  defp verdict(condition, run, mission, output, opts) do
    case condition.check(run, mission, output, opts) do
      {:ok, %{} = verdict} ->
        verdict = Map.new(verdict, fn {key, value} -> {AshAgent.Storable.text(key), value} end)

        # Read from what the host returned, before it is made storable: that must not make
        # a verdict of something that was none.
        verdict
        |> AshAgent.Storable.data()
        |> Map.put("verdict", Verdict.normal(verdict["verdict"]))

      {:error, reason} ->
        reason = AshAgent.Storable.reason(reason)
        unchecked(run, "the done-condition gave no verdict: #{reason}")

      _other ->
        unchecked(run, "the done-condition gave no verdict")
    end
  rescue
    error -> unchecked(run, "the done-condition raised: #{AshAgent.Storable.raised(error)}")
  catch
    kind, _value -> unchecked(run, not_returned(kind))
  end

  defp unchecked(run, reason),
    do: %{
      "verdict" => "insufficient",
      "criteria_lock" => run.criteria_lock,
      "criteria" => [],
      "reasons" => [reason]
    }

  defp route(run, _version, output, %{"verdict" => "met"} = verdict, counts, opts),
    do:
      record_verdict(
        run,
        Map.merge(counts, %{outcome: :completed, output: output, verdict: verdict}),
        opts
      )

  defp route(run, version, output, %{"verdict" => "not_met"} = verdict, counts, opts) do
    if run.repair_count < max_repairs(version) do
      repair = Journal.user_step(Verdict.repair_prompt(verdict))

      record_verdict(
        run,
        Map.merge(counts, %{steps: [repair], outcome: :queued, repairs: 1, verdict: verdict}),
        opts
      )
    else
      record_verdict(
        run,
        Map.merge(counts, %{
          outcome: :failed,
          output: output,
          verdict: verdict,
          failure_class: :rejected,
          error_code: "criteria_not_met"
        }),
        opts
      )
    end
  end

  defp route(run, _version, output, verdict, counts, opts) do
    record_verdict(
      run,
      Map.merge(counts, %{
        outcome: :waiting,
        blocked_on: :review,
        output: output,
        verdict: verdict
      }),
      opts
    )
  end

  # --- records -------------------------------------------------------------

  # A record that moves a run under a mission on its verdict: as `record/3`, and once the
  # write holds, the verdict event (`AshAgent.Mission.Verdict.emit/3`).
  defp record_verdict(run, input, opts) do
    case record_step(run, input, opts) do
      {:ok, recorded} ->
        Verdict.emit(recorded, :done_condition, input[:verdict])
        {:ok, recorded.status}

      {:stop, result} ->
        result
    end
  end

  # A record that ends the step: its outcome is the step's.
  defp record(run, input, opts) do
    case record_step(run, input, opts) do
      {:ok, recorded} -> {:ok, recorded.status}
      {:stop, result} -> result
    end
  end

  # `{:ok, run}` as recorded, or `{:stop, result}` with the step's result when the record
  # was refused: `:superseded` when the lease moved on; otherwise (a tool call that
  # cannot be requested, say) the run is failed with the error's class.
  defp record_step(run, input, opts) do
    case write(run, input, opts) do
      {:ok, recorded} ->
        {:ok, recorded}

      {:error, error} ->
        cond do
          lost?(error) ->
            {:stop, {:ok, :superseded}}

          input[:outcome] == :failed ->
            log_refused(run, error)
            {:stop, {:error, error}}

          true ->
            log_refused(run, error)
            {:stop, fail_with(run, error, opts)}
        end
    end
  end

  # A refused step write that fails the run is logged in full: the row keeps only its
  # class and code (`fail_with/3`), and a host's own records may say nothing more. An error
  # quotes the value it refuses, so a host that encrypts content gets its kind only.
  defp log_refused(run, error) do
    text =
      if Sealed.encrypts?(run.__struct__),
        do: refused_kind(error),
        else: Exception.message(error)

    Logger.error("agent run #{run.id}: step write refused: " <> text)
  end

  defp refused_kind(error) do
    {class, code} = Failure.classify(error)
    "#{class} #{with_cause(code, error)} (#{cause(error)})"
  end

  # A record under the lease is refused as stale for two reasons: another claim holds the
  # run now, or another write moved the row while the lease stayed ours (a person paused the
  # run or raised its budget, on a host that locks every write to a row). Only the first
  # takes the step from this worker. After the second the same record is written on the run
  # as it now stands, so the model call it holds is neither lost nor made again. A record that
  # ends a child also writes the run above it, which its siblings write too.
  @write_attempts 5

  # The answer, the verdict that quotes it and the turns the run adds from it (a repair turn
  # quotes the verdict's reasons) are stored as text: a NUL in them is shown as `\\u0000`
  # (`AshAgent.Storable`) rather than failing the write.
  defp write(run, input, opts) do
    input =
      Enum.reduce([:output, :verdict, :steps], input, fn key, acc ->
        if Map.has_key?(acc, key), do: Map.update!(acc, key, &AshAgent.Storable.mark/1), else: acc
      end)

    attempts = if Child.child?(run), do: Child.attempts(), else: @write_attempts
    write(run, input, opts, attempts)
  end

  defp write(run, input, opts, attempts) do
    run
    |> Ash.Changeset.for_update(:record_step, Map.put(input, :epoch, run.lease_epoch), opts)
    |> Ash.update()
    |> case do
      {:error, error} when attempts > 1 ->
        with true <- stale?(error), {:ok, current} <- still_held(run, opts) do
          write(current, input, opts, attempts - 1)
        else
          _lost_or_refused -> {:error, error}
        end

      result ->
        result
    end
  end

  defp still_held(%resource{} = run, opts) do
    case Ash.get(resource, run.id, opts) do
      {:ok, current} ->
        if held?(current, run),
          do: {:ok, %{current | __metadata__: Map.merge(current.__metadata__, run.__metadata__)}},
          else: :lost

      _unreadable ->
        :lost
    end
  end

  # Whether `current`, the row as it now stands, is still the run this worker claimed.
  defp held?(current, run),
    do: current.status == :running and current.lease_epoch == run.lease_epoch

  defp fail_with(run, error, opts) do
    {class, code} = Failure.classify(error)
    class = if class in AshAgent.Invocation.failure_classes(), do: class, else: :permanent

    fail(run, class, with_cause(code, error), opts)
  end

  # An error no class names (`"error"`) keeps what kind of error it was, so a failed run
  # says why without its log: the innermost exception's module, and for a database
  # error its SQLSTATE condition (`"error: Postgrex.Error untranslatable_character"`).
  # Never the error's message, which may quote the data being written.
  defp with_cause("error", error), do: String.slice("error: " <> cause(error), 0, 256)
  defp with_cause(code, _error), do: code

  defp cause(%{__struct__: Postgrex.Error, postgres: %{code: code}}) when is_atom(code),
    do: "Postgrex.Error #{code}"

  defp cause(%{errors: [first | _]}), do: cause(first)
  defp cause(%{error: inner}) when is_map(inner), do: cause(inner)

  # Ash keeps an unknown error as its message only; a database error's message starts
  # with its SQLSTATE and condition, which is all that is taken from it.
  defp cause(%{__struct__: module, error: inner}) when is_binary(inner) do
    case Regex.run(~r/\bERROR [0-9A-Z]{5} \(([a-z_]+)\)/, inner) do
      [_, condition] -> "Postgrex.Error #{condition}"
      nil -> inspect(module)
    end
  end

  defp cause(%{__struct__: module}), do: inspect(module)
  defp cause(_error), do: "unknown"

  defp fail(run, class, code, opts),
    do: record(run, %{outcome: :failed, failure_class: class, error_code: code}, opts)

  # --- helpers -------------------------------------------------------------

  # What a tool is run with, in the loop and when a step runs an in-loop read again: the
  # executing actor, the run's tenant, and the run in the action context.
  defp tool_context(run, actor, opts),
    do: %{actor: actor, tenant: opts[:tenant], context: %{ash_agent: %{run_id: run.id}}}

  # The step as a `[:ash_agent, :run, :step]` span (`AshAgent.OpenTelemetry`), inside
  # the host's `around_step` so it runs under the trace context restored there.
  defp traced(run, opts) do
    metadata = %{run: run, agent_version: run.__metadata__[:agent_version]}

    :telemetry.span([:ash_agent, :run, :step], metadata, fn ->
      result = Sealed.raised(run.__struct__, fn -> run_claimed(run, opts) end)
      {result, Map.put(metadata, :result, Sealed.result(result, run.__struct__))}
    end)
  end

  defp around(run, fun) do
    runtime = Info.runtime(run.__struct__)

    if function_exported?(runtime, :around_step, 2),
      do: runtime.around_step(run, fun),
      else: fun.()
  end

  defp version!(run, opts) do
    Ash.get!(Info.agent_version(run.__struct__), run.agent_version_id,
      tenant: opts[:tenant],
      authorize?: false
    )
  end

  defp max_repairs(version) do
    limits = Map.new(version.limits || %{}, fn {key, value} -> {to_string(key), value} end)
    limits["max_repairs"] || 0
  end

  # What a call used, by its usage as the provider reports it; nothing when it reports none.
  defp used(usage) do
    prompt = usage(usage, :input_tokens)

    %{
      prompt_tokens: prompt,
      output_tokens: usage(usage, :output_tokens),
      cached_prompt_tokens: usage |> cached() |> min(prompt)
    }
  end

  # The input tokens read from the provider's cache, only when the usage says its input tokens
  # include them: a provider that counts them apart has left them out already, and usage that
  # does not say is counted at face value.
  defp cached(%{input_includes_cached: true} = usage), do: usage(usage, :cached_tokens)
  defp cached(_usage), do: 0

  defp usage(usage, key) when is_map(usage) do
    case Map.get(usage, key) do
      n when is_integer(n) and n >= 0 -> n
      _ -> 0
    end
  end

  defp usage(_usage, _key), do: 0

  defp no_authority(reason)
       when is_atom(reason) and not is_nil(reason) and not is_boolean(reason),
       do: String.slice("no_authority: #{reason}", 0, 256)

  defp no_authority(_reason), do: "no_authority"

  # A write that matched no row: the epoch or the journal moved on, the run was
  # cancelled, or another claim took it.
  defp stale?(%Ash.Error.Changes.StaleRecord{}), do: true
  defp stale?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &stale?/1)
  defp stale?(_error), do: false

  defp lost?(%Ash.Error.Changes.StaleRecord{}), do: true

  defp lost?(%Ash.Error.Changes.InvalidAttribute{field: field})
       when field in [:status, :blocked_on] do
    true
  end

  defp lost?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &lost?/1)
  defp lost?(_error), do: false
end
