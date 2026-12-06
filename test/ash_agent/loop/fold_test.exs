# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Loop.FoldTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias AshAgent.Loop.Fold

  defp tool(i, text), do: %{role: :tool, tool_call_id: "c#{i}", content: [%{text: text}]}

  defp many(n, size),
    do:
      [%{role: :user, content: "go"}] ++ for(i <- 1..n, do: tool(i, String.duplicate("x", size)))

  test "a prompt under the threshold is left alone" do
    messages = many(10, 100)
    assert Fold.fold(messages, 1_000_000) == messages
  end

  test "past the threshold old results are shortened in blocks, and the recent ones kept" do
    messages = many(30, 4_000)
    # ~120k chars: a window of 100k tokens puts it past 60%.
    folded = Fold.fold(messages, 50_000)

    results = Enum.filter(folded, &(&1.role == :tool))

    shortened =
      Enum.count(results, &(hd(&1.content).text =~ "left out when the context was folded"))

    # 30 results, keep 6, block 8: 24 foldable, 24 in whole blocks.
    assert shortened == 24
    assert Enum.take(results, -6) == Enum.take(Enum.filter(messages, &(&1.role == :tool)), -6)
    assert String.length(hd(hd(results).content).text) < 600
  end

  test "the cut moves in whole blocks, so calls share a folded prefix" do
    base = many(30, 4_000)
    first = Fold.fold(base, 50_000)
    next = Fold.fold(base ++ [tool(31, String.duplicate("x", 4_000))], 50_000)

    folded = fn msgs ->
      Enum.count(msgs, &(&1.role == :tool and hd(&1.content).text =~ "left out"))
    end

    assert folded.(first) == 24
    assert folded.(next) == 24
  end

  test "options set the share, the results kept and the head" do
    messages = many(10, 1_000)
    folded = Fold.fold(messages, 2_000, fold_at: 0.1, keep: 2, block: 1, head: 50)

    results = Enum.filter(folded, &(&1.role == :tool))
    assert Enum.count(results, &(hd(&1.content).text =~ "left out")) == 8
  end

  test "short results are never shortened" do
    messages = many(20, 100)
    assert Fold.fold(messages, 100, fold_at: 0.0, keep: 0, block: 1) == messages
  end

  test "the latest tool result is never folded, whatever :keep says" do
    messages = many(30, 4_000)

    for keep <- [0, -3] do
      folded = Fold.fold(messages, 50_000, keep: keep, block: 1)
      assert List.last(folded) == List.last(messages)
    end
  end

  test "a tool message with no content is passed over" do
    messages = [%{role: :tool, tool_call_id: "c0"}] ++ many(30, 4_000)
    assert is_list(Fold.fold(messages, 50_000, block: 1))
  end
end
