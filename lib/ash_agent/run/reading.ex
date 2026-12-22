# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Reading do
  @moduledoc """
  How a run is doing, for a person who looks after it: when it last got somewhere, how long it
  has been silent, and one reading with its reasons.

  `read/3` is a pure function over recorded facts. It reads nothing and decides nothing: the
  host gathers the facts as the person asking, and says how long is too long.

      AshAgent.Run.Reading.read(facts, DateTime.utc_now(),
        recent: 120, pickup: 180, recovery: 180, attempts: 3
      )

  ## The readings

  | `reading` | What is known |
  |---|---|
  | `:moving` | It got somewhere within `recent` seconds, and what it does next is in hand |
  | `:thinking` | Nothing lately, and something recorded says it is in hand: a lease that holds, a wait shorter than its limit, a child at work |
  | `:waiting_on_person` | It goes no further until a person decides, answers or raises a limit |
  | `:stalled` | Something that should have happened by now did not. The reason names what, since when and against which limit |
  | `:paused` | A person paused it, or a run above it |
  | `:not_known` | A fact it would rest on is missing or cannot be read |
  | `:completed`, `:failed`, `:cancelled` | It ended, as its status says |

  Where several hold, the worst is said and all are in `reasons`, the deciding one first: an end,
  then a pause, then a stall, a person, a fact that is not known, and only then `:thinking` and
  `:moving`.

  ## Progress

  Progress is work that was recorded: a turn of the model in the run's journal, or a tool call
  that succeeded. A claim, a recovery, a resume, a raised limit and a person's decision are not.
  They change what happens next and are no sign that anything did.

  **Silence never makes a run stalled.** A model call can take long, and so can a person.
  `silent_for` is said beside the reading, and the reading rests on something else:

    * a **lease** that ran out and was not taken back within `recovery` seconds. A lease is the
      only heartbeat there is: whoever works on a run or a call holds one;
    * **attempts**: the run was claimed more than `attempts` times since it last recorded a
      turn (`claims_since_turn`). Each claim looked healthy while it lasted;
    * **time since a recorded event**, against a limit: queued, approved, decided or due, and
      not picked up within `pickup` seconds.

  ## A run and its children

  Each run is read alone, from its own facts, and its children are read the same way beside it
  (`children`). What a parent waits for is its own business, though: one that waits on a child
  that is stalled is stalled, and says which child. `stuck` names every stalled run below, however
  well the parent itself does. A run its host parked for a person (`blocked_on: :needs_person`,
  `AshAgent.Run.park_reasons/0`) is not stalled: it reads as `:waiting_on_person`, and is not in
  `stuck`.

  ## An approved call is not a finished one

  `open_calls` lists the run's calls that have not ended, each with its `state`
  (`call_state/1`). One that was approved and has not run is `:approved_not_run`, and stays so
  when it is refused as stale or cancelled before it ran. Only `:done` is done, and only the
  invocation that ran says so.

  ## The facts

  Maps with these keys. A key that is missing, or whose value is not what is expected (a field
  that was not loaded, or may not be read), is **not known**; `nil` says there is none.

  The run: `id`, `agent_key`, `status`, `blocked_on`, `paused_at`, `lease_expires_at`,
  `claims_since_turn` as the row has them, and

    * `started_at`, `changed_at`: when the row was created and last written;
    * `last_turn`, `last_call`: `%{id: id, at: instant}`, the last turn of the model in its
      journal and its last call that succeeded by itself, or nil;
    * `calls_changed_at`: when any of its calls was last written, or nil;
    * `paused_above`: the id of a run above it that is paused, or nil. Only asked of the run
      `read/3` is given: below it, it is worked out;
    * `calls`: its calls that have not ended, and `children`: the runs it started, each a map
      like this one, or `:unknown` when not all of them can be read.

  A call: `id`, `target`, `status`, `lease_expires_at`, `next_attempt_at`, `deadline_at`,
  `approval_expires_at`, `resolution_requested_at`, `attempt_count` as the row has them, and

    * `approved?`: whether a person approved it (`approved_by_id`);
    * `changed_at`: when the row was last written;
    * `decided_at`: when a person decided or answered what it waits for, where that was not
      applied yet, or nil;
    * `for_person?`: for one that was handed on, whether a person has it;
    * `child_id`: for one that was handed on to a child run, the child's id, or nil.

  ## The reasons

  Each is a map with a `code` and what it is about: `call`, `target`, `child`, `run`, `since`,
  `until`, `limit` (seconds, or claims), `attempts`, `waits_on`, `fact`, whichever there are. The
  codes are fixed words, for a host to put in its reader's language.

  | `code` | Means |
  |---|---|
  | `:paused`, `:paused_above` | a person paused it, or `run`, which is above it |
  | `:lease_held`, `:lease_expired` | a worker has it until `until`; its lease ran out at `since` |
  | `:queued`, `:call_ready` | it waits for a worker since `since`, or the call is tried again at `until` |
  | `:claimed_without_turn` | it was claimed `attempts` times since its last turn |
  | `:calls_ended` | its calls have all ended, and it has to read them |
  | `:needs_approval`, `:needs_answer`, `:needs_resolution`, `:needs_decision` | a person has to: approve the call, answer, settle what came of it, or act on `waits_on` (`:budget`, `:limit`, `:review`, `:needs_person`) |
  | `:decided_not_applied` | a person did, or their time ran out, and the call has not moved on |
  | `:approved_not_run` | the call was approved, and has not run: it waits as `:call_ready` does |
  | `:handed_on`, `:deadline_passed` | the call is done elsewhere until `until`; it was due at `since` |
  | `:outcome_unknown` | what came of the call is being looked up |
  | `:child_at_work`, `:child_ended`, `:child_waits`, `:child_paused`, `:child_stalled` | how the child it waits for is |
  | `:not_known` | `fact` is missing or cannot be read |
  """

  @readings [
    :moving,
    :thinking,
    :waiting_on_person,
    :stalled,
    :paused,
    :not_known,
    :completed,
    :failed,
    :cancelled
  ]

  @ended [:completed, :failed, :cancelled]
  @limits [:recent, :pickup, :recovery, :attempts]

  @enforce_keys [:run_id, :reading, :reasons, :last_progress, :silent_for, :open_calls, :children]
  defstruct [
    :run_id,
    :agent_key,
    :status,
    :reading,
    :reasons,
    :last_progress,
    :silent_for,
    :open_calls,
    :children,
    stuck: []
  ]

  @typedoc "One reading."
  @type reading ::
          :moving
          | :thinking
          | :waiting_on_person
          | :stalled
          | :paused
          | :not_known
          | :completed
          | :failed
          | :cancelled

  @typedoc "Why: a `code` and what it is about."
  @type reason :: %{required(:code) => atom(), optional(atom()) => term()}

  @typedoc "How far a call is. Only `:done` is done."
  @type call_state ::
          :awaiting_approval
          | :awaiting_answer
          | :approved_not_run
          | :not_run
          | :running
          | :handed_on
          | :outcome_unknown
          | :done
          | :failed
          | :not_known

  @type t :: %__MODULE__{
          run_id: String.t() | :unknown,
          agent_key: String.t() | :unknown,
          status: atom(),
          reading: reading(),
          reasons: [reason()],
          last_progress: %{kind: :turn | :call, id: term(), at: DateTime.t()} | nil | :unknown,
          silent_for: non_neg_integer() | nil | :unknown,
          open_calls:
            [%{id: term(), target: term(), state: call_state(), attempts: term()}] | :unknown,
          children: [t()] | :unknown,
          stuck: [String.t()]
        }

  @doc "Every reading there is."
  @spec readings() :: [reading()]
  def readings, do: @readings

  @doc """
  Reads a run from its facts at `now`, with its children below it.

  `limits`, all required, the first three in seconds:

    * `:recent`: how old the last progress of a run that is `:moving` may be;
    * `:pickup`: how long work that is due may wait for a worker. At least the interval of the
      host's sweeps, with some room;
    * `:recovery`: how long after a lease ran out it should have been taken back. The same;
    * `:attempts`: how many claims without a turn are no reason to worry.
  """
  @spec read(map(), DateTime.t(), keyword() | map()) :: t()
  def read(facts, %DateTime{} = now, limits) do
    limits = Map.new(limits)

    for key <- @limits, not is_integer(limits[key]) do
      raise ArgumentError, "the limit #{inspect(key)} must be given, as a whole number"
    end

    read_run(facts, fact(facts, :paused_above, &text_or_nil/1), now, limits)
  end

  defp read_run(facts, paused_above, now, limits) do
    status = fact(facts, :status, &atom/1)
    paused_at = fact(facts, :paused_at, &instant_or_nil/1)
    id = fact(facts, :id, &text/1)
    children = children(facts, below(paused_at, id, paused_above), now, limits)
    calls = fact(facts, :calls, &list/1)
    progress = progress(facts)

    at = Map.merge(limits, %{now: now, calls: calls, children: children})

    verdicts =
      if status in @ended, do: [], else: verdicts(facts, status, paused_at, paused_above, at)

    %__MODULE__{
      run_id: id,
      agent_key: fact(facts, :agent_key, &text/1),
      status: status,
      reading: if(status in @ended, do: status, else: reading(verdicts, progress, at)),
      reasons: reasons(verdicts, progress),
      last_progress: progress,
      silent_for: if(status in @ended, do: nil, else: silent_for(progress, facts, now)),
      open_calls: open_calls(calls),
      children: children,
      stuck: stuck(children)
    }
  end

  # What a child has above it: its parent's own pause, or what holds its parent.
  defp below(%DateTime{}, id, _above), do: id
  defp below(:unknown, _id, nil), do: :unknown
  defp below(_not_paused, _id, above), do: above

  defp children(facts, paused_above, now, limits) do
    with list when is_list(list) <- fact(facts, :children, &list/1),
         do: Enum.map(list, &read_run(&1, paused_above, now, limits))
  end

  defp stuck(:unknown), do: []

  defp stuck(children) do
    Enum.flat_map(children, fn child ->
      if(child.reading == :stalled, do: [child.run_id], else: []) ++ child.stuck
    end)
  end

  # --- progress ------------------------------------------------------------

  defp progress(facts) do
    case {sign(facts, :last_turn, :turn), sign(facts, :last_call, :call)} do
      {:unknown, _} -> :unknown
      {_, :unknown} -> :unknown
      {nil, call} -> call
      {turn, nil} -> turn
      {turn, call} -> Enum.max_by([turn, call], & &1.at, DateTime)
    end
  end

  defp sign(facts, key, kind) do
    case Map.get(facts, key, :unknown) do
      nil -> nil
      %{id: id, at: %DateTime{} = at} -> %{kind: kind, id: id, at: at}
      _unreadable -> :unknown
    end
  end

  # Since the last progress, or since the run was started when there was none.
  defp silent_for(:unknown, _facts, _now), do: :unknown
  defp silent_for(%{at: at}, _facts, now), do: age(at, now)

  defp silent_for(nil, facts, now) do
    with %DateTime{} = at <- fact(facts, :started_at, &instant/1), do: age(at, now)
  end

  # --- the reading ---------------------------------------------------------

  # What a verdict is worth, the worst first. `:held` is work that is in hand and shows no life
  # of its own: it never makes a run `:moving`.
  @order [:paused, :stalled, :person, :unknown, :held, :alive]

  defp reading(verdicts, progress, at) do
    case Enum.find(@order, fn kind -> Enum.any?(verdicts, &match?({^kind, _}, &1)) end) do
      :paused -> :paused
      :stalled -> :stalled
      :person -> :waiting_on_person
      :unknown -> :not_known
      in_hand -> in_hand(in_hand, progress, at)
    end
  end

  defp in_hand(_in_hand, :unknown, _at), do: :not_known

  defp in_hand(:alive, %{at: last}, at),
    do: if(age(last, at.now) <= at.recent, do: :moving, else: :thinking)

  defp in_hand(_in_hand, _progress, _at), do: :thinking

  defp reasons([], _progress), do: []

  defp reasons(verdicts, progress) do
    missing = if progress == :unknown, do: [unknown(:last_progress)], else: []

    (verdicts ++ missing)
    |> Enum.sort_by(fn {kind, _reason} -> Enum.find_index(@order, &(&1 == kind)) end)
    |> Enum.map(&elem(&1, 1))
  end

  # --- what the run's own state says ---------------------------------------

  # `at`: the limits, with `now`, the run's calls and its children as they were read.
  defp verdicts(facts, status, %DateTime{} = since, _above, at),
    do: [{:paused, %{code: :paused, since: since}} | in_flight(facts, status, at)]

  defp verdicts(facts, status, _not_paused, above, at) when is_binary(above),
    do: [{:paused, %{code: :paused_above, run: above}} | in_flight(facts, status, at)]

  defp verdicts(facts, status, paused_at, above, at) do
    if(paused_at == :unknown, do: [unknown(:paused_at)], else: []) ++
      if(above == :unknown, do: [unknown(:paused_above)], else: []) ++
      at_work(status, facts, at)
  end

  # What goes on while a run is paused: the step it had claimed, and the calls it had asked for.
  # That nothing claims it is what the pause is for.
  defp in_flight(facts, :running, at), do: [lease(facts, at)]

  defp in_flight(_facts, _status, %{calls: calls} = at) when is_list(calls),
    do: Enum.map(calls, &call(&1, at))

  defp in_flight(_facts, _status, _at), do: []

  defp at_work(:queued, facts, at),
    do: [due(facts, :changed_at, %{code: :queued}, :alive, at) | claims(facts, at)]

  defp at_work(:running, facts, at), do: [lease(facts, at) | claims(facts, at)]

  defp at_work(:waiting, facts, at) do
    case fact(facts, :blocked_on, &atom/1) do
      on when on in [:tools, :human] ->
        waits_on_calls(facts, at)

      on when on in [:budget, :limit, :review, :needs_person] ->
        [person(:needs_decision, %{waits_on: on})]

      _not_known ->
        [unknown(:blocked_on)]
    end
  end

  defp at_work(_not_known, _facts, _at), do: [unknown(:status)]

  # Claimed again and again, and never a turn: its worker dies, or its model call fails, every
  # time. Between two claims the lease looks well.
  defp claims(facts, at) do
    case fact(facts, :claims_since_turn, &count/1) do
      :unknown ->
        [unknown(:claims_since_turn)]

      count when count > at.attempts ->
        [{:stalled, %{code: :claimed_without_turn, attempts: count, limit: at.attempts}}]

      _few ->
        []
    end
  end

  defp waits_on_calls(_facts, %{calls: :unknown}), do: [unknown(:calls)]

  # Its calls have ended, and something has to wake it.
  defp waits_on_calls(facts, %{calls: []} = at),
    do: [due(facts, :calls_changed_at, %{code: :calls_ended}, :held, at)]

  defp waits_on_calls(_facts, %{calls: calls} = at), do: Enum.map(calls, &call(&1, at))

  # --- what a call's state says --------------------------------------------

  defp call(call, at) do
    {kind, reason} = call(fact(call, :status, &atom/1), call, at)
    about = %{call: fact(call, :id, &text/1), target: fact(call, :target, &text/1)}
    {kind, Map.merge(reason, about)}
  end

  defp call(status, call, at) when status in [:requested, :awaiting_approval],
    do: asked(call, :needs_approval, fact(call, :approval_expires_at, &instant_or_nil/1), at)

  defp call(:request_info, call, at), do: asked(call, :needs_answer, nil, at)

  defp call(:ready, call, at) do
    approved? = fact(call, :approved?, &bool/1) == true
    code = if approved?, do: :approved_not_run, else: :call_ready
    reason = %{code: code, attempts: fact(call, :attempt_count, &count/1)}

    case fact(call, :next_attempt_at, &instant_or_nil/1) do
      :unknown ->
        unknown(:next_attempt_at)

      nil ->
        due(call, :changed_at, reason, :held, at)

      next ->
        if DateTime.after?(next, at.now),
          do: {:held, Map.put(reason, :until, next)},
          else: due(call, :next_attempt_at, reason, :held, at)
    end
  end

  defp call(:executing, call, at), do: lease(call, at)

  defp call(:dispatched, call, at) do
    case fact(call, :child_id, &text_or_nil/1) do
      :unknown -> unknown(:child_id)
      nil -> handed_on(call, %{code: :handed_on}, at)
      id -> child(id, call, at)
    end
  end

  defp call(:outcome_unknown, call, at) do
    case fact(call, :resolution_requested_at, &instant_or_nil/1) do
      :unknown ->
        unknown(:resolution_requested_at)

      nil ->
        reason = %{code: :outcome_unknown, attempts: fact(call, :attempt_count, &count/1)}
        due(call, :changed_at, reason, :held, at)

      _asked ->
        asked(call, :needs_resolution, nil, at)
    end
  end

  defp call(_not_known, _call, _at), do: unknown(:call_status)

  # A person has it, until they decided or their time ran out. From then on it is the host's
  # sweep that has to move it.
  defp asked(call, code, expires, at) do
    case fact(call, :decided_at, &instant_or_nil/1) do
      :unknown ->
        unknown(:decided_at)

      nil when expires == :unknown ->
        unknown(:approval_expires_at)

      nil when is_nil(expires) ->
        person(code, %{})

      nil ->
        if DateTime.after?(expires, at.now),
          do: person(code, %{until: expires}),
          else: due(call, :approval_expires_at, %{code: :decided_not_applied}, :held, at)

      _decided ->
        due(call, :decided_at, %{code: :decided_not_applied}, :held, at)
    end
  end

  defp handed_on(call, reason, at) do
    deadline = fact(call, :deadline_at, &instant/1)

    cond do
      deadline == :unknown -> unknown(:deadline_at)
      not DateTime.after?(deadline, at.now) -> overdue(call, at)
      true -> handed_on(fact(call, :for_person?, &bool/1), call, deadline, reason, at)
    end
  end

  defp handed_on(:unknown, _call, _deadline, _reason, _at), do: unknown(:for_person?)
  defp handed_on(true, call, deadline, _reason, at), do: asked(call, :needs_answer, deadline, at)

  defp handed_on(false, _call, deadline, reason, _at),
    do: {:held, Map.put(reason, :until, deadline)}

  defp overdue(call, at), do: due(call, :deadline_at, %{code: :deadline_passed}, :held, at)

  # A call that started a child is as its child is.
  defp child(_id, _call, %{children: :unknown}), do: unknown(:children)

  defp child(id, call, at) do
    case Enum.find(at.children, &(&1.run_id == id)) do
      nil ->
        unknown(:children)

      %{reading: :stalled} ->
        {:stalled, %{code: :child_stalled, child: id}}

      %{reading: :waiting_on_person} ->
        person(:child_waits, %{child: id})

      %{reading: :paused} ->
        person(:child_paused, %{child: id})

      %{reading: :not_known} ->
        unknown(:child, %{child: id})

      %{reading: working} when working in [:moving, :thinking] ->
        {:held, %{code: :child_at_work, child: id}}

      # A child that ends closes its call with it: one that still stands does so until its
      # own deadline.
      _ended ->
        handed_on(call, %{code: :child_ended, child: id}, at)
    end
  end

  # --- what a verdict rests on ---------------------------------------------

  defp lease(facts, at) do
    case fact(facts, :lease_expires_at, &instant/1) do
      :unknown ->
        unknown(:lease_expires_at)

      expires ->
        if DateTime.after?(expires, at.now),
          do: {:alive, %{code: :lease_held, until: expires}},
          else: late(expires, %{code: :lease_expired}, :held, at.recovery, at)
    end
  end

  # Work that has been due since the instant under `key`, for some worker to pick up.
  defp due(facts, key, reason, in_hand, at) do
    case fact(facts, key, &instant/1) do
      :unknown -> unknown(key)
      since -> late(since, reason, in_hand, at.pickup, at)
    end
  end

  defp late(since, reason, in_hand, limit, at) do
    kind = if age(since, at.now) <= limit, do: in_hand, else: :stalled
    {kind, Map.merge(reason, %{since: since, limit: limit})}
  end

  defp person(code, about), do: {:person, Map.put(about, :code, code)}

  defp unknown(fact, about \\ %{}),
    do: {:unknown, Map.merge(about, %{code: :not_known, fact: fact})}

  # --- calls ---------------------------------------------------------------

  defp open_calls(:unknown), do: :unknown

  defp open_calls(calls) do
    Enum.map(calls, fn call ->
      %{
        id: fact(call, :id, &text/1),
        target: fact(call, :target, &text/1),
        state: call_state(call),
        attempts: fact(call, :attempt_count, &count/1)
      }
    end)
  end

  @doc """
  How far a call is, from the facts of its invocation (`status` and `approved?`). A step of a
  run that waits for a call is finished when this says `:done` or `:failed`, and not when the
  call was approved.
  """
  @spec call_state(map()) :: call_state()
  def call_state(call) do
    case fact(call, :status, &atom/1) do
      status when status in [:requested, :awaiting_approval] -> :awaiting_approval
      :request_info -> :awaiting_answer
      :executing -> :running
      :dispatched -> :handed_on
      :outcome_unknown -> :outcome_unknown
      :succeeded -> :done
      :failed -> :failed
      status when status in [:ready, :rejected, :stale, :cancelled] -> not_run(call)
      _not_known -> :not_known
    end
  end

  defp not_run(call) do
    case fact(call, :approved?, &bool/1) do
      true -> :approved_not_run
      false -> :not_run
      :unknown -> :not_known
    end
  end

  # --- facts ---------------------------------------------------------------

  # What is there and is what it should be, or `:unknown`. A field that was not loaded, or that
  # may not be read, is a struct in its place.
  defp fact(facts, key, read), do: facts |> Map.get(key, :unknown) |> read.()

  defp instant(%DateTime{} = at), do: at
  defp instant(_other), do: :unknown

  defp instant_or_nil(nil), do: nil
  defp instant_or_nil(other), do: instant(other)

  defp text(value) when is_binary(value), do: value
  defp text(_other), do: :unknown

  defp text_or_nil(nil), do: nil
  defp text_or_nil(other), do: text(other)

  defp atom(value) when is_atom(value) and not is_nil(value), do: value
  defp atom(_other), do: :unknown

  defp bool(value) when is_boolean(value), do: value
  defp bool(_other), do: :unknown

  defp count(value) when is_integer(value) and value >= 0, do: value
  defp count(_other), do: :unknown

  defp list(value) when is_list(value), do: value
  defp list(_other), do: :unknown

  defp age(at, now), do: max(DateTime.diff(now, at, :second), 0)
end
