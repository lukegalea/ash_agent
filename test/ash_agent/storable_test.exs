# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.StorableTest do
  use ExUnit.Case, async: true

  alias AshAgent.Storable

  @nul <<0>>

  test "a NUL is replaced by a visible mark, not dropped" do
    assert Storable.mark("a" <> @nul <> "b") == "a\\u0000b"
    assert Storable.mark("clean") == "clean"
  end

  test "marks inside nested maps, lists and keys" do
    input = %{
      ("a" <> @nul) => [%{"x" => "1" <> @nul}, "ok"],
      "n" => %{"deep" => %{"deeper" => ["z" <> @nul]}}
    }

    assert Storable.mark(input) == %{
             "a\\u0000" => [%{"x" => "1\\u0000"}, "ok"],
             "n" => %{"deep" => %{"deeper" => ["z\\u0000"]}}
           }
  end

  test "two keys that differ only by a NUL stay two keys" do
    input = %{("a" <> @nul) => 1, "a" => 2}
    assert map_size(Storable.mark(input)) == 2
  end

  test "nul_paths names nested values and keys" do
    input = %{"a" => [%{"b" => "x" <> @nul}], ("k" <> @nul) => 1}
    assert Enum.sort(Storable.nul_paths(input)) == ["a.0.b", "k\\u0000"]
  end

  test "structs and non-binaries pass through" do
    now = DateTime.utc_now()

    assert Storable.mark(%{"t" => now, "n" => 1, "a" => :atom}) == %{
             "t" => now,
             "n" => 1,
             "a" => :atom
           }
  end
end
