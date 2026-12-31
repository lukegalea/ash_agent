# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.ProvideTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias AshAgent.Provide
  alias AshAgent.Provide.Clock

  describe "with/3 scoping" do
    test "get/1 answers a scoped need and :error otherwise" do
      refute Provide.active?()
      assert Provide.get(:clock) == :error

      Provide.with(%{clock: :my_clock}, fn ->
        assert Provide.active?()
        assert Provide.context() == :eval
        assert Provide.get(:clock) == {:ok, :my_clock}
        assert Provide.get(:http) == :error
      end)

      refute Provide.active?()
      assert Provide.context() == nil
    end

    test "an inner scope overrides per key and restores on exit" do
      Provide.with(%{clock: :outer, http: :outer_http}, fn ->
        Provide.with(%{clock: :inner}, fn ->
          assert Provide.get(:clock) == {:ok, :inner}
          assert Provide.get(:http) == {:ok, :outer_http}
        end)

        assert Provide.get(:clock) == {:ok, :outer}
        assert Provide.get(:http) == {:ok, :outer_http}
      end)
    end

    test "a raise still restores the outer scope" do
      Provide.with(%{clock: :outer}, fn ->
        assert_raise(RuntimeError, fn ->
          Provide.with(%{clock: :inner}, fn -> raise "boom" end)
        end)

        assert Provide.get(:clock) == {:ok, :outer}
      end)
    end

    test "context is :scenario by explicit option and refuses :live" do
      Provide.with(%{clock: :c}, [context: :scenario], fn ->
        assert Provide.context() == :scenario
      end)

      assert_raise ArgumentError, ~r/never widens liveness/, fn ->
        Provide.with(%{clock: :c}, [context: :live], fn -> :ok end)
      end
    end
  end

  describe "the clock read point" do
    test "answers utc_now with no clock in scope" do
      now = Clock.now()
      assert %DateTime{} = now
      assert DateTime.compare(now, DateTime.utc_now()) in [:lt, :eq, :gt]
    end

    test "answers the scoped clock when one is provided" do
      frozen = Clock.Fixed.at(~U[2026-01-01 00:00:00Z])

      Provide.with(%{clock: frozen}, fn ->
        assert Clock.now() == ~U[2026-01-01 00:00:00Z]
      end)
    end
  end
end
