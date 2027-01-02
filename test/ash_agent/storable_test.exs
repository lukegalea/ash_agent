# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.StorableTest do
  use ExUnit.Case, async: true

  alias AshAgent.Storable
  alias AshAgent.Test.Encoded.{Label, Shown}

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

  # A small term whose JSON doubles with each level.
  defp shared(levels), do: Enum.reduce(1..levels, "x", fn _level, term -> [term, term] end)
  defp nested(levels), do: Enum.reduce(1..levels, "x", fn _level, term -> [term] end)
  defp depth([item | _]), do: 1 + depth(item)
  defp depth(_term), do: 0

  # A term that is written out in full takes more memory than this process may have.
  defp within_memory(fun) do
    Task.async(fn ->
      Process.flag(:max_heap_size, %{size: 50_000_000, kill: true, error_logger: false})
      fun.()
    end)
    |> Task.await(30_000)
  end

  test "data makes JSON data of any term" do
    assert Storable.data(%{1 => :b, a: [nil, true, 1.5, "x" <> @nul, <<0xFF>>, <<1::3>>]}) ==
             %{"1" => "b", "a" => [nil, true, 1.5, "x\\u0000", "\uFFFD", "<<1::size(3)>>"]}

    assert Storable.data([{:a, 1}, [1 | 2], Decimal.new("1.5"), ~D[2026-01-01], ~T[10:00:00]]) ==
             ["{:a, 1}", "[1 | 2]", "1.5", "2026-01-01", "10:00:00"]

    assert {:ok, _} = Jason.encode(Storable.data(%{self() => make_ref(), {1, 2} => &is_nil/1}))
  end

  test "a struct without a usable JSON form is stored as its type name" do
    opaque = %Opaque{a: "NOTE"}
    broken = %Shown{id: <<255>>, note: "NOTE"}

    assert Storable.data(opaque) == "AshAgent.StorableTest.Opaque"
    assert Storable.data(broken) == "AshAgent.Test.Encoded.Shown"
    assert Storable.data(%Shown{id: 1, note: "NOTE"}) == %{"id" => 1}
    assert Storable.data(%Label{label: "l", note: "NOTE"}) == "l"

    for struct <- [
          opaque,
          broken,
          %Label{label: "l", note: "NOTE"},
          %{~D[2026-01-01] | day: "NOTE"}
        ],
        term <- [
          struct,
          {struct},
          [struct | 1],
          {[%{struct => struct}]},
          %{struct => 1},
          {%{a: struct}}
        ],
        made <- [inspect(Storable.data(term)), Storable.text(term), Storable.reason(term)] do
      refute made =~ "NOTE"
    end

    assert Storable.data({:at, ~D[2026-01-01], opaque}) ==
             "{:at, ~D[2026-01-01], AshAgent.StorableTest.Opaque}"
  end

  test "data leaves out what is nested too deeply" do
    assert Storable.data(nested(100)) == nested(100)

    for deep <- [nested(20_000), Enum.reduce(1..20_000, 1, &%{&1 => &2})] do
      made = Storable.data(deep)
      assert Jason.encode!(made) =~ "(left out: nested too deeply)"
      assert byte_size(Jason.encode!(made)) < 2_000
    end

    assert depth(Storable.data(nested(20_000))) == 100
    assert is_binary(Storable.data({nested(20_000)}))
  end

  test "data leaves out a number of more than 1,000 digits" do
    most = Integer.pow(10, 1_000) - 1
    assert Storable.data([most, -most]) == [most, -most]

    for number <- [most + 1, -most - 1, Integer.pow(10, 1_000_000)] do
      left_out = "(left out: a number of more than 1,000 digits)"
      assert Storable.data(%{"n" => [number]}) == %{"n" => [left_out]}
      assert Storable.text(number) == left_out
      refute Storable.data({number}) =~ "000"
      assert Storable.data(Decimal.new(1, abs(number), 0)) == "Decimal"
    end
  end

  test "data stops writing out a term that repeats itself at its size limit" do
    within_memory(fn ->
      for term <- [shared(60), %{"a" => shared(60)}, Enum.reduce(1..60, 1, &%{&1 => &2, 0 => &2})] do
        json = term |> Storable.data() |> Jason.encode!()
        assert json =~ "(left out: too large)"
        assert byte_size(json) < 20_000_000
      end

      # An encoder would write it all out before its size was known.
      assert Storable.data(%Shown{id: shared(60)}) == "AshAgent.Test.Encoded.Shown"
      assert byte_size(Storable.data({shared(60)})) < 10_000
      assert :error = Storable.fit(shared(60), 32_768)
    end)
  end

  test "data cuts a text past its size limit and says so" do
    made = Storable.data(["a", String.duplicate("é", 5_000_000), "b"])
    assert ["a", text, "(left out: too large)"] = made
    assert String.valid?(text)
    assert String.ends_with?(text, "… (left out: too large)")
  end

  test "fit takes what fits to the byte, whole, and nothing else" do
    for term <- [
          "abc",
          "",
          [],
          %{},
          [1, 2.5, nil],
          %{"a" => ["é\n", %{b: true}]},
          12_345_678_901_234
        ] do
      size = term |> Storable.data() |> Jason.encode!() |> byte_size()
      assert Storable.fit(term, size) == {:ok, Storable.data(term), size}
      assert Storable.fit(term, size - 1) == :error
    end

    assert Storable.fit([Integer.pow(10, 1_000)], 32_768) == :error
    assert Storable.fit(nested(200), 32_768) == :error
  end

  test "text and reason never raise, and what was raised is its type" do
    assert Storable.text({:timeout, 5}) == "{:timeout, 5}"
    assert Storable.text(~c"timeout") == "timeout"
    assert Storable.text(~D[2026-01-01]) == "2026-01-01"
    assert Storable.text(%{a: 1}) == "%{a: 1}"
    assert Storable.text([1 | 2]) == "[1 | 2]"
    assert Storable.reason("a" <> @nul) == "a\\u0000"
    assert Storable.reason(:timeout) == ":timeout"
    assert Storable.reason(RuntimeError.exception("offline" <> @nul)) == "offline\\u0000"
    assert Storable.raised(RuntimeError.exception("NOTE")) == "RuntimeError"
    assert Storable.reason({:raised, RuntimeError.exception("NOTE")}) == "{:raised, RuntimeError}"
  end
end
