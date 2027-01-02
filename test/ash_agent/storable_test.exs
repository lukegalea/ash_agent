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

  defmodule Opaque do
    @moduledoc false
    defstruct [:a]
  end

  test "data makes JSON data of any term" do
    assert Storable.data(%{1 => :b, a: [nil, true, 1.5, "x" <> @nul, <<0xFF>>, <<1::3>>]}) ==
             %{"1" => "b", "a" => [nil, true, 1.5, "x\\u0000", "\uFFFD", "<<1::size(3)>>"]}

    assert Storable.data([{:a, 1}, [1 | 2], Decimal.new("1.5"), ~D[2026-01-01], %Opaque{a: 1}]) ==
             ["{:a, 1}", "[1 | 2]", "1.5", "2026-01-01", inspect(%Opaque{a: 1})]

    assert {:ok, _} = Jason.encode(Storable.data(%{self() => make_ref(), {1, 2} => &is_nil/1}))
  end
end
