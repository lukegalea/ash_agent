# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Loop.GuardsTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias AshAgent.Loop.Guards

  defp call(id, name, args),
    do: %{id: id, function: %{name: name, arguments: Jason.encode!(args)}}

  defp assistant(calls), do: %{role: :assistant, content: [], tool_calls: calls}
  defp result(id, text), do: %{role: :tool, tool_call_id: id, content: [%{text: text}]}

  # One assistant turn per call, each followed by its result.
  defp history(specs) do
    specs
    |> Enum.with_index()
    |> Enum.flat_map(fn {{name, args, text}, i} ->
      id = "c#{i}"
      [assistant([call(id, name, args)]), result(id, text)]
    end)
  end

  @ok ~s({"ok":true,"result":"x"})
  @green ~s({"ok":true,"result":{"exit_status":0,"passed":3}})
  @red ~s({"ok":true,"result":{"exit_status":2,"failures":[{"test":"t"}]}})

  test "a clean short history steers nothing" do
    messages =
      [%{role: :system, content: "s"}, %{role: :user, content: "do x"}] ++
        history([{"read_file", %{"path" => "a"}, @ok}])

    verdict = Guards.evaluate(messages)
    assert verdict.notes == []
    assert verdict.fail == nil
  end

  test "an identical call repeated steers at 3 and fails at 5" do
    three = history(for _ <- 1..3, do: {"read_file", %{"path" => "a"}, @ok})
    assert [note] = Guards.evaluate(three).notes
    assert note =~ "same arguments 3 times"

    five = history(for _ <- 1..5, do: {"read_file", %{"path" => "a"}, @ok})
    assert {"loop_repeat", _reason} = Guards.evaluate(five).fail
  end

  test "edit then the same test, five times over, is not a repeat" do
    test_call = {"test", %{"target" => "test/note_test.exs"}, @green}

    h =
      history(
        for i <- 1..5,
            step <- [
              {"edit", %{"path" => "lib/a.ex", "old_text" => "v#{i}", "new_text" => "v#{i + 1}"},
               @ok},
              test_call
            ],
            do: step
      )

    verdict = Guards.evaluate(h)
    assert verdict.fail == nil
    assert verdict.stats.max_repeat == 1
  end

  test "the same test five times with no edit between is a repeat" do
    test_call = {"test", %{"target" => "test/note_test.exs"}, @green}
    h = history([{"edit", %{"path" => "lib/a.ex"}, @ok}] ++ List.duplicate(test_call, 5))
    assert {"loop_repeat", _reason} = Guards.evaluate(h).fail
  end

  test "a failed edit does not reset the repeat count" do
    read = {"read", %{"path" => "lib/a.ex"}, @ok}
    bad_edit = {"edit", %{"path" => "lib/a.ex"}, ~s({"ok":false,"error":"stale digest"})}
    h = history([read, read, read, bad_edit, read, read])
    assert {"loop_repeat", _reason} = Guards.evaluate(h).fail
  end

  test "argument order does not hide a repeat" do
    a = Jason.encode!(%{"path" => "a", "limit" => 5})
    b = ~s({"limit":5,"path":"a"})

    messages =
      Enum.flat_map(1..5, fn i ->
        raw = if rem(i, 2) == 0, do: a, else: b

        [
          assistant([%{id: "c#{i}", function: %{name: "read", arguments: raw}}]),
          result("c#{i}", @ok)
        ]
      end)

    assert {"loop_repeat", _reason} = Guards.evaluate(messages).fail
  end

  test "reads without an edit steer at 15 and fail at 40; an edit resets the count" do
    reads = fn n -> for i <- 1..n, do: {"read_file", %{"path" => "f#{i}"}, @ok} end

    assert Enum.any?(
             Guards.evaluate(history(reads.(15))).notes,
             &(&1 =~ "15 read or search calls")
           )

    assert {"no_progress_reading", _reason} = Guards.evaluate(history(reads.(40))).fail

    reset = history(reads.(20) ++ [{"edit", %{"path" => "x"}, @ok}] ++ reads.(3))
    assert Guards.evaluate(reset).stats.reads_since_edit == 3
  end

  test "the same failing test run again steers at 2 and fails at 4" do
    t = {"run_tests", %{"target" => "test/a_test.exs"}, @red}
    assert Enum.any?(Guards.evaluate(history([t, t])).notes, &(&1 =~ "failed 2 times"))
    assert {"rerun_failing", _reason} = Guards.evaluate(history([t, t, t, t])).fail
  end

  test "an edit between failing runs breaks the rerun streak" do
    t = {"run_tests", %{"target" => "test/a_test.exs"}, @red}
    e = {"edit", %{"path" => "lib/a.ex", "new_text" => "x"}, @ok}
    assert Guards.evaluate(history([t, t, e, t])).stats.failing_reruns == 1
  end

  test "print debugging in an edit is flagged" do
    h = history([{"edit", %{"path" => "a.ex", "new_text" => "IO.inspect(x)"}, @ok}])
    assert Enum.any?(Guards.evaluate(h).notes, &(&1 =~ "print debugging"))
  end

  test "an unchecked edit asks for the narrowest test; a passing run clears it" do
    e = {"edit", %{"path" => "a.ex", "new_text" => "x"}, @ok}
    assert Enum.any?(Guards.evaluate(history([e])).notes, &(&1 =~ "1 edit(s) not yet checked"))

    green = {"test", %{"target" => "t"}, @green}
    refute Enum.any?(Guards.evaluate(history([e, green])).notes, &(&1 =~ "not yet checked"))
  end

  test "a tool call written as text is flagged" do
    messages = [
      %{
        role: :assistant,
        content: [%{text: ~s(<tool_call>{"name":"read"}</tool_call>)}],
        tool_calls: []
      }
    ]

    assert Enum.any?(Guards.evaluate(messages).notes, &(&1 =~ "wrote a tool call as text"))
  end

  test "a text-call check with no assistant message yet is quiet" do
    assert Guards.evaluate([%{role: :user, content: "go"}]).notes == []
    assert Guards.evaluate([%{role: :system, content: "s"}]).notes == []
    assert Guards.evaluate([]).notes == []
  end

  test "a failed edit changes nothing: it does not reset the reads or the failing reruns" do
    reads = for i <- 1..16, do: {"read_file", %{"path" => "f#{i}"}, @ok}
    failed_edit = {"edit", %{"path" => "x"}, ~s({"ok":false,"error":"no match"})}

    stats =
      Guards.evaluate(history(reads ++ [failed_edit, {"read_file", %{"path" => "g"}, @ok}])).stats

    assert stats.reads_since_edit == 17

    t = {"run_tests", %{"target" => "test/a_test.exs"}, @red}
    assert Guards.evaluate(history([t, failed_edit, t])).stats.failing_reruns == 2
  end

  test "a host's tool names extend the defaults, after any prefix__" do
    h = history(for i <- 1..4, do: {"kit__peek", %{"path" => "f#{i}"}, @ok})
    assert Guards.evaluate(h).stats.reads_since_edit == 0

    assert Guards.evaluate(h, tools: [read: ["peek"]]).stats.reads_since_edit == 4
  end

  test "thresholds are plain options" do
    h = history(for _ <- 1..2, do: {"read", %{"path" => "a"}, @ok})
    assert {"loop_repeat", _reason} = Guards.evaluate(h, repeat: {1, 2}).fail
    assert Guards.evaluate(h).fail == nil
  end

  test "a host decides what a failed result is" do
    t = {"test", %{"target" => "t"}, "FAILED"}
    h = history([t, t])

    assert Guards.evaluate(h, failed?: fn _name, result -> result == "FAILED" end).stats.failing_reruns ==
             2
  end

  test "evaluate is total over junk" do
    assert %{notes: [], fail: nil} = Guards.evaluate(:nope)
    assert %{fail: nil} = Guards.evaluate([%{role: :assistant, tool_calls: [:junk, %{}]}, 1, nil])
  end

  describe "a user turn" do
    @note %{role: :user, content: "the register is fixed: try again"}

    test "starts the repeat, rerun and reading counts again" do
      repeats = history(for _ <- 1..5, do: {"read_file", %{"path" => "a"}, @ok})
      reruns = history(for _ <- 1..4, do: {"test", %{"target" => "t"}, @red})
      reads = history(for i <- 1..40, do: {"read", %{"path" => "f#{i}"}, @ok})

      for {messages, code} <- [
            {repeats, "loop_repeat"},
            {reruns, "rerun_failing"},
            {reads, "no_progress_reading"}
          ] do
        assert {^code, _reason} = Guards.evaluate(messages).fail

        verdict = Guards.evaluate(messages ++ [@note])
        assert verdict.fail == nil
        assert %{max_repeat: 0, reads_since_edit: 0, failing_reruns: 0} = verdict.stats
        assert verdict.stats.tool_calls == Guards.evaluate(messages).stats.tool_calls
      end
    end

    test "is counted from: what follows it trips the guards as before" do
      five = history(for _ <- 1..5, do: {"read_file", %{"path" => "a"}, @ok})
      task = %{role: :user, content: "do x"}

      assert {"loop_repeat", _reason} = Guards.evaluate([task | five]).fail
      assert {"loop_repeat", _reason} = Guards.evaluate(five ++ [@note] ++ five).fail
    end

    test "leaves what the workspace still holds: unchecked edits and debug prints" do
      edit = {"edit", %{"path" => "lib/a.ex", "new_text" => "IO.inspect(x)"}, @ok}
      verdict = Guards.evaluate(history([edit]) ++ [@note])

      assert %{unverified_edits: 1, edits: 1} = verdict.stats
      assert Enum.any?(verdict.notes, &(&1 =~ "print debugging"))
      assert Enum.any?(verdict.notes, &(&1 =~ "not yet checked"))
    end
  end
end
