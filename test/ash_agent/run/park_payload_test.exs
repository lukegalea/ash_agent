# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.ParkPayloadTest do
  @moduledoc "What a park's payload may hold (`AshAgent.Run.Park`)."

  use ExUnit.Case, async: true

  alias AshAgent.Run.Park

  @valid %{kind: :other, detail: "SYNTHETIC: the lookup is down"}

  test "takes each kind, with no evidence unless it is given" do
    for kind <- Park.kinds() do
      assert {:ok, %Park{kind: ^kind, detail: "SYNTHETIC: the lookup is down", evidence: []}} =
               Park.new(%{@valid | kind: kind})
    end

    assert {:ok, %Park{evidence: ["tool_call:c1"]}} =
             Park.new(Map.put(@valid, :evidence, ["tool_call:c1"]))
  end

  test "reads a payload a model wrote, with string keys" do
    assert {:ok, %Park{kind: :test_looks_wrong, detail: "SYNTHETIC", evidence: ["a.exs"]}} =
             Park.new(%{
               "kind" => "test_looks_wrong",
               "detail" => "SYNTHETIC",
               "evidence" => ["a.exs"]
             })
  end

  test "refuses a kind that is missing, nil or not one of them" do
    assert {:error, _} = Park.new(Map.delete(@valid, :kind))

    for kind <- [nil, "", :needs_person, "approved", 1, %{}],
        do: assert({:error, _} = Park.new(%{@valid | kind: kind}), inspect(kind))
  end

  test "refuses a detail that is missing, nil or blank" do
    assert {:error, _} = Park.new(Map.delete(@valid, :detail))

    for detail <- [nil, "", "  \n\t", %{}, ["a"]],
        do: assert({:error, _} = Park.new(%{@valid | detail: detail}), inspect(detail))
  end

  test "refuses evidence that is not a bounded list of references" do
    assert {:ok, _} = Park.new(Map.put(@valid, :evidence, List.duplicate("r", 20)))

    for evidence <- [
          List.duplicate("r", 21),
          [String.duplicate("r", 501)],
          [%{"path" => "a.exs"}],
          "a.exs"
        ],
        do:
          assert({:error, _} = Park.new(Map.put(@valid, :evidence, evidence)), inspect(evidence))
  end

  test "cuts a detail that is too long, counted in codepoints" do
    assert {:ok, %{detail: detail}} = Park.new(%{@valid | detail: String.duplicate("a", 9_000)})
    assert String.length(detail) == 2_000

    # One grapheme, two codepoints.
    assert {:ok, %{detail: detail}} =
             Park.new(%{@valid | detail: String.duplicate("e\u0301", 2_000)})

    assert length(String.codepoints(detail)) == 2_000
  end

  test "cuts a detail that is too long on a word boundary" do
    words = String.duplicate("licence ", 300)
    assert {:ok, %{detail: detail}} = Park.new(%{@valid | detail: words})
    assert detail == String.trim_trailing(String.duplicate("licence ", 250))

    # A word that ends on the limit is kept whole.
    exact = String.duplicate("a", 1_996) <> " end more"
    assert {:ok, %{detail: detail}} = Park.new(%{@valid | detail: exact})
    assert String.ends_with?(detail, " end")

    # One long token near the start: cut mid-word rather than lose most of the text.
    token = "see " <> String.duplicate("x", 3_000)
    assert {:ok, %{detail: detail}} = Park.new(%{@valid | detail: token})
    assert String.length(detail) == 2_000
  end

  test "keeps what a text column can hold: a NUL is shown, a bad byte replaced" do
    assert {:ok, park} = Park.new(%{kind: :other, detail: "a\0b\xFFc", evidence: ["x\0"]})
    assert park.detail == "a\\u0000b\uFFFDc"
    assert park.evidence == ["x\\u0000"]
  end

  test "a payload built without new/1 is checked by it" do
    assert {:error, _} = Park.new(struct(Park, kind: :approved, detail: "SYNTHETIC"))
    assert {:error, _} = Park.new(struct(Park, kind: :other))
  end
end
