# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Loop.Guards do
  @moduledoc """
  Loop and stall guards, read over the conversation a model is about to see. Pure:
  the input is the message list, the output is a verdict: steering notes for this
  call, and a fail-fast classification when a hard limit is crossed.

  The history is the state. Every count is recomputed from the messages on each call,
  so the guards keep no storage and give the same answer when a step is repeated.

  ## A user turn starts the counts again

  The identical-call, reading and rerun counts are read over what follows the last
  `:user` message: the task, or the latest turn since. A person's note (`resume`,
  `continue`, a `decide :repair`) is one, so a run carried on does not meet the count
  it was stopped on before the model has read the note. So is a turn the run adds
  itself (a repair request, a self-check, the report prompt); each of those is capped,
  by `max_repairs` or to once a run.

  The edits are read over the whole conversation: an edit not yet checked by a passing
  test, or one that added print debugging, is still in the workspace after the turn.

  | guard | steer at | fail at | code |
  |---|---|---|---|
  | an identical tool call repeated since the last edit | 3 | 5 | `loop_repeat` |
  | read or search calls since the last edit | 15 | 40 | `no_progress_reading` |
  | the same failing test run again, no edit between | 2 | 4 | `rerun_failing` |
  | an edit that adds print debugging | 1 | | |
  | a tool call written as text | 1 | | |
  | edits not yet checked by a passing test | 1 | | |

  ## Which calls are edits, tests and reads

  By the tool's name, after any `prefix__` (the last `__` segment). The defaults are
  `edit`/`write`/`edit_file`/`write_file`, `test`/`run_tests`, and
  `read`/`read_file`/`grep`/`glob`/`list_files`/`search`. A host adds its own names
  with `tools: [edit: [...], test: [...], read: [...]]`, which extend the defaults.
  A call that is none of these is `:other`: it counts only for the identical-call
  guard.

  ## Options

    * `:repeat`, `:reads`, `:reruns`: `{steer_at, fail_at}`, defaults `{3, 5}`,
      `{15, 40}` and `{2, 4}`;
    * `:tools`: extra tool names, as above;
    * `:failed?`: `fn tool_name, result_text -> boolean`, whether a call's result
      failed. The default reads a result that starts `{"ok":false` as failed, and a
      test result without `"exit_status":0` as failed.

  ## What counts as a repeat

  A repeat counts only since the last user turn and the last successful edit. An edit changes the
  workspace, so a call identical to one made before it (running the test that covers
  the edited file, reading the edited range) can return something new; only an
  identical call with no change in between cannot. A failed edit changes nothing and
  does not reset the count. A command that writes files without being an edit tool is
  not seen as an edit: repeating it still counts. Running a failing test again with
  no edit between is the third guard's case.
  """

  @edit ~w(edit write edit_file write_file)
  @test ~w(test run_tests)
  @read ~w(read read_file grep glob list_files search)

  @print_debug ~r/\bIO\.inspect\b|\bdbg\(|\bIO\.puts\b|\bLogger\.debug\b/

  @type verdict :: %{
          notes: [String.t()],
          fail: nil | {code :: String.t(), reason :: String.t()},
          stats: map()
        }

  @doc "Evaluates `messages`, a list of ReqLLM messages (or maps shaped like them)."
  @spec evaluate([map()], keyword()) :: verdict()
  def evaluate(messages, opts \\ [])

  def evaluate(messages, opts) when is_list(messages) do
    classes = classes(opts)
    failed? = Keyword.get(opts, :failed?, &default_failed?/2)
    calls = calls(messages, classes, failed?)
    turn_calls = messages |> since_user_turn() |> calls(classes, failed?)
    {repeat_steer, repeat_fail} = Keyword.get(opts, :repeat, {3, 5})
    {reads_steer, reads_fail} = Keyword.get(opts, :reads, {15, 40})
    {reruns_steer, reruns_fail} = Keyword.get(opts, :reruns, {2, 4})

    stats = %{
      tool_calls: length(calls),
      max_repeat: max_repeat(turn_calls),
      reads_since_edit: reads_since_edit(turn_calls),
      failing_reruns: failing_reruns(turn_calls),
      unverified_edits: unverified_edits(calls),
      edits: Enum.count(calls, &(&1.class == :edit))
    }

    {notes, fail} =
      {[], nil}
      |> repeat_guard(stats, repeat_steer, repeat_fail)
      |> reading_guard(stats, reads_steer, reads_fail)
      |> rerun_guard(stats, reruns_steer, reruns_fail)
      |> print_debug_guard(calls)
      |> text_call_guard(messages)
      |> self_check_guard(stats)

    %{notes: Enum.reverse(notes), fail: fail, stats: stats}
  end

  def evaluate(_messages, _opts), do: %{notes: [], fail: nil, stats: %{}}

  # --- the calls -------------------------------------------------------------

  defp classes(opts) do
    extra = Keyword.get(opts, :tools, [])

    %{
      edit: @edit ++ Keyword.get(extra, :edit, []),
      test: @test ++ Keyword.get(extra, :test, []),
      read: @read ++ Keyword.get(extra, :read, [])
    }
  end

  # What follows the last user turn; the whole conversation when it has none.
  defp since_user_turn(messages) do
    messages
    |> Enum.reverse()
    |> Enum.take_while(&(not match?(%{role: :user}, &1)))
    |> Enum.reverse()
  end

  defp calls(messages, classes, failed?) do
    results =
      for %{role: :tool} = m <- messages, into: %{} do
        {Map.get(m, :tool_call_id), text(m)}
      end

    for %{role: :assistant} = m <- messages,
        call <- List.wrap(Map.get(m, :tool_calls)) do
      {id, name, args} = call_parts(call)
      result = Map.get(results, id)

      %{
        id: id,
        name: name,
        args: args,
        class: class(name, classes),
        result: result,
        failed?: is_binary(result) and failed?.(name, result)
      }
    end
  end

  defp call_parts(%{id: id, function: %{name: name, arguments: args}}), do: {id, name, args || ""}

  defp call_parts(%{"id" => id, "function" => %{"name" => n, "arguments" => a}}),
    do: {id, n, a || ""}

  defp call_parts(%{id: id, name: name} = c), do: {id, name, Map.get(c, :arguments, "")}
  defp call_parts(_), do: {nil, "unknown", ""}

  defp class(name, classes) do
    base = name |> to_string() |> String.split("__") |> List.last()

    cond do
      base in classes.edit -> :edit
      base in classes.test -> :test
      base in classes.read -> :read
      true -> :other
    end
  end

  defp default_failed?(name, result) do
    base = name |> to_string() |> String.split("__") |> List.last()

    if base in @test do
      not Regex.match?(~r/"exit_status"\s*:\s*0\b/, result)
    else
      Regex.match?(~r/\A\s*\{\s*"ok"\s*:\s*false/, result)
    end
  end

  defp text(%{content: content}) when is_binary(content), do: content

  defp text(%{content: parts}) when is_list(parts) do
    Enum.map_join(parts, fn
      %{text: t} when is_binary(t) -> t
      t when is_binary(t) -> t
      _ -> ""
    end)
  end

  defp text(_), do: ""

  # --- stats -----------------------------------------------------------------

  defp max_repeat(calls) do
    case calls
         |> Enum.reverse()
         |> Enum.take_while(&(not edited?(&1))) do
      [] ->
        0

      since_edit ->
        since_edit
        |> Enum.frequencies_by(&{&1.name, normalize(&1.args)})
        |> Map.values()
        |> Enum.max()
    end
  end

  # An edit that went through. A failed edit changes nothing, so it resets no count.
  defp edited?(call), do: call.class == :edit and not call.failed?

  defp normalize(args) when is_binary(args) do
    case Jason.decode(args) do
      {:ok, map} -> map
      _ -> String.trim(args)
    end
  end

  defp normalize(args), do: args

  defp reads_since_edit(calls) do
    calls
    |> Enum.reverse()
    |> Enum.take_while(&(not edited?(&1)))
    |> Enum.count(&(&1.class == :read))
  end

  # Consecutive failing runs of one identical test call at the tail, with no edit
  # between them (reads may come between).
  defp failing_reruns(calls) do
    tail = calls |> Enum.reverse() |> Enum.take_while(&(not edited?(&1)))

    case Enum.filter(tail, &(&1.class == :test)) do
      [last | _] = tests ->
        if last.failed? do
          key = {last.name, normalize(last.args)}

          tests
          |> Enum.take_while(&({&1.name, normalize(&1.args)} == key and &1.failed?))
          |> length()
        else
          0
        end

      [] ->
        0
    end
  end

  # Edits since the last passing test run.
  defp unverified_edits(calls) do
    calls
    |> Enum.reverse()
    |> Enum.take_while(&(not (&1.class == :test and not &1.failed?)))
    |> Enum.count(&(&1.class == :edit and not &1.failed?))
  end

  # --- guards ----------------------------------------------------------------

  defp repeat_guard({notes, fail}, %{max_repeat: n}, _steer, fail_at) when n >= fail_at,
    do: {notes, fail || {"loop_repeat", "the same tool call was made #{n} times"}}

  defp repeat_guard({notes, fail}, %{max_repeat: n}, steer, _fail_at) when n >= steer do
    {[
       "You have made the same tool call with the same arguments #{n} times. " <>
         "Its result will not change: use what you already have, or try a different approach."
       | notes
     ], fail}
  end

  defp repeat_guard(acc, _stats, _steer, _fail_at), do: acc

  defp reading_guard({notes, fail}, %{reads_since_edit: n}, _steer, fail_at) when n >= fail_at,
    do: {notes, fail || {"no_progress_reading", "#{n} reads without an edit"}}

  defp reading_guard({notes, fail}, %{reads_since_edit: n}, steer, _fail_at) when n >= steer do
    {[
       "You have made #{n} read or search calls since your last edit. You have enough context: " <>
         "make the edit now, or give your answer if the task needs no edit."
       | notes
     ], fail}
  end

  defp reading_guard(acc, _stats, _steer, _fail_at), do: acc

  defp rerun_guard({notes, fail}, %{failing_reruns: n}, _steer, fail_at) when n >= fail_at do
    {notes,
     fail || {"rerun_failing", "the same failing test ran #{n} times with no edit between"}}
  end

  defp rerun_guard({notes, fail}, %{failing_reruns: n}, steer, _fail_at) when n >= steer do
    {[
       "The same test has failed #{n} times in a row with no change in between; running it again will " <>
         "fail the same way. Read its failure report (the failing test, file:line and message), fix the " <>
         "cause, then run only that test again."
       | notes
     ], fail}
  end

  defp rerun_guard(acc, _stats, _steer, _fail_at), do: acc

  defp print_debug_guard({notes, fail}, calls) do
    if Enum.any?(
         calls,
         &(&1.class == :edit and is_binary(&1.args) and Regex.match?(@print_debug, &1.args))
       ) do
      {[
         "One of your edits adds print debugging (IO.inspect, dbg, IO.puts or Logger.debug). Do not debug " <>
           "with prints: the test tool reports each failure with its location and message. Remove the " <>
           "debugging lines before you finish."
         | notes
       ], fail}
    else
      {notes, fail}
    end
  end

  defp text_call_guard({notes, fail}, messages) do
    last = messages |> Enum.reverse() |> Enum.find(&match?(%{role: :assistant}, &1))

    if is_map(last) and List.wrap(Map.get(last, :tool_calls)) == [] and
         Regex.match?(~r/<tool_call>|"name"\s*:\s*"[a-z_]+"\s*,\s*"arguments"/, text(last)) do
      {[
         "Your last message wrote a tool call as text. Tools only run when you call them: make the call " <>
           "itself."
         | notes
       ], fail}
    else
      {notes, fail}
    end
  end

  defp self_check_guard({notes, fail}, %{unverified_edits: n}) when n > 0 do
    {[
       "You have #{n} edit(s) not yet checked. Before you answer, run the narrowest test that covers " <>
         "your change, once."
       | notes
     ], fail}
  end

  defp self_check_guard(acc, _stats), do: acc
end
