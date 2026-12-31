# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.ProvideNotProvidedTest do
  @moduledoc """
  The provide seam at the executor's `simulate` path: a not-live invocation of a
  target whose effects declaration names a need refuses, recorded `failed` /
  `:denied` / `"not_provided"`, when no provider is in scope; it is answered from
  the run's fixtures when one is. `:live` ignores providers entirely (that is
  the `claim_and_run` arm, not this one).
  """

  use ExUnit.Case, async: true

  alias AshAgent.Provide
  alias AshAgent.Provide.Clock

  # A minimal invocation row carrying the effects snapshot the executor reads:
  # the target declares needs through its effects declaration, and the
  # snapshot carries them as strings exactly as `to_map/1` writes them.
  defp row(needs) do
    %{
      target: "AshAgent.Test.Thing.clock_action",
      mode: :eval,
      effects: %{"needs" => needs}
    }
  end

  describe "check_needs/2" do
    test "a declared need with no provider answers the typed refusal" do
      assert {:ok, %{need: :clock, target: "AshAgent.Test.Thing.clock_action"}} =
               Provide.check_needs(["clock"], row(["clock"]).target)
    end

    test "every declared need is checked; the first unmet names the refusal" do
      Provide.with(%{clock: Clock.Fixed.at(~U[2026-01-01 00:00:00Z])}, fn ->
        assert {:ok, %{need: :http}} =
                 Provide.check_needs(["clock", "http"], row(["clock", "http"]).target)
      end)
    end

    test "provided needs pass" do
      Provide.with(%{clock: Clock.Fixed.at(~U[2026-01-01 00:00:00Z])}, fn ->
        assert Provide.check_needs(["clock"], row(["clock"]).target) == :ok
      end)
    end

    test "a target with no declared needs passes with no scope" do
      assert Provide.check_needs(nil, row(nil).target) == :ok
      assert Provide.check_needs([], row([]).target) == :ok
    end
  end

  describe "the NotProvided struct" do
    test "carries the need and the target, and reads as the refusal" do
      exception = AshAgent.Provide.NotProvided.exception(need: :clock, target: "M.f")

      assert exception.need == :clock
      assert Exception.message(exception) =~ ~r/need :clock/
      assert Exception.message(exception) =~ ~r/not provided outside :live/
    end
  end
end
