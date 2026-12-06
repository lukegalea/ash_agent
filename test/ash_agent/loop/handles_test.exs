# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Loop.HandlesTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias AshAgent.Loop.Handles

  @text String.duplicate("abc ", 2_000) <> "NEEDLE" <> String.duplicate("def ", 500)

  test "peek reads a window and says where the next one starts" do
    assert %{"offset" => 0, "length" => 4_000, "total" => total, "next_offset" => 4_000} =
             Handles.peek(@text, %{})

    assert total == String.length(@text)
    assert %{"next_offset" => nil, "length" => 5} = Handles.peek("hello", %{"offset" => 0})
  end

  test "peek bounds its arguments" do
    assert %{"length" => 16_000} =
             Handles.peek(String.duplicate("x", 40_000), %{"limit" => 1_000_000})

    assert %{"offset" => 5, "length" => 0, "next_offset" => nil} =
             Handles.peek("hello", %{"offset" => 99})

    assert %{"length" => 3} = Handles.peek("hello", %{"offset" => "2", "limit" => "3"})
  end

  test "grep finds a case-insensitive substring with its offset and context" do
    assert {:ok, %{"matches" => 1, "truncated" => false, "shown" => [hit]}} =
             Handles.grep(@text, %{"pattern" => "needle", "context" => 0})

    assert hit["offset"] == 8_000
    assert hit["text"] == "NEEDLE"
  end

  test "grep shows at most 60 matches and says so" do
    assert {:ok, %{"matches" => 100, "truncated" => true, "shown" => shown}} =
             Handles.grep(String.duplicate("a ", 100), %{"pattern" => "a"})

    assert length(shown) == 60
  end

  test "grep refuses a blank pattern" do
    assert {:error, :bad_pattern} = Handles.grep("abc", %{"pattern" => "  "})
    assert {:error, :bad_pattern} = Handles.grep("abc", %{})
  end
end
