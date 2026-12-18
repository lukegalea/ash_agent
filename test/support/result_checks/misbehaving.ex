# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.ResultChecks.Misbehaving do
  @moduledoc """
  A result check for tests that does what its options say instead of ruling: `raise: true`
  raises, `answer: term` answers `term`, which may be no ruling at all. With neither it
  passes.
  """

  @behaviour AshAgent.ResultCheck

  @impl true
  def check(_result, _call, opts) do
    cond do
      opts[:raise] -> raise ArgumentError, "SYNTHETIC: the check broke"
      Keyword.has_key?(opts, :answer) -> opts[:answer]
      true -> :ok
    end
  end
end
