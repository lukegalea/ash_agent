# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.LoopTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias AshAgent.Loop

  defp call(id, name, args),
    do: %{id: id, function: %{name: name, arguments: Jason.encode!(args)}}

  defp assistant(calls), do: %{role: :assistant, content: [], tool_calls: calls}
  defp result(id, text), do: %{role: :tool, tool_call_id: id, content: [%{text: text}]}

  defp repeated(n) do
    [%{role: :user, content: "go"}] ++
      Enum.flat_map(1..n, fn i ->
        [assistant([call("c#{i}", "read", %{"path" => "a"})]), result("c#{i}", ~s({"ok":true}))]
      end)
  end

  test "a clean conversation goes through unchanged" do
    messages = repeated(1)
    assert {:ok, ^messages} = Loop.prepare_messages(messages)
  end

  test "notes are added as one last user message, and nothing before it changes" do
    messages = repeated(3)
    assert {:ok, prepared} = Loop.prepare_messages(messages)

    assert Enum.take(prepared, length(messages)) == messages
    assert [%{role: :user} = note] = Enum.drop(prepared, length(messages))

    assert Enum.map_join(note.content, & &1.text) =~
             "same tool call with the same arguments 3 times"
  end

  test "a hard limit fails the run with the guard's code, as a permanent failure" do
    assert {:fail, :permanent, "loop_repeat", reason} = Loop.prepare_messages(repeated(5))
    assert reason =~ "5 times"
  end

  test "guards: false turns the guards off" do
    assert {:ok, messages} = Loop.prepare_messages(repeated(5), guards: false)
    assert length(messages) == length(repeated(5))
  end

  test "a context window adds fold and a nudge; without one there is neither" do
    big = [%{role: :user, content: String.duplicate("x", 40_000)}]

    assert %{context_used: nil, notes: []} = Loop.prepare(big)
    assert %{context_used: used, notes: [nudge]} = Loop.prepare(big, context_window: 20_000)
    assert used > 0.5
    assert nudge =~ "% full"
  end

  test "it emits one guard event with the verdict" do
    ref = make_ref()
    me = self()

    :telemetry.attach(
      {__MODULE__, ref},
      [:ash_agent, :loop, :guard],
      fn _event, measurements, metadata, _config -> send(me, {ref, measurements, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach({__MODULE__, ref}) end)

    Loop.prepare(repeated(5))
    assert_receive {^ref, %{notes: 0}, %{fail: {"loop_repeat", _reason}, stats: %{max_repeat: 5}}}
  end

  test "junk messages with no window are passed over" do
    assert %{fail: nil} = Loop.prepare([1, nil, :x])
  end

  test "an error inside fold or guards fails the run, never passes the messages unguarded" do
    # A window of 0 cannot be a share of anything.
    assert {:fail, :permanent, "loop_guard_error", reason} =
             Loop.prepare_messages(repeated(5), context_window: 0)

    assert is_binary(reason)

    assert {:fail, :permanent, "loop_guard_error", _reason} =
             Loop.prepare_messages([1, nil, :x], context_window: 1_000)
  end
end
