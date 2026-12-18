# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.ResultChecks.Judge do
  @moduledoc """
  A verifier judge for tests (`AshAgent.VerifyWith.Judge`). It answers the verdict set with
  `set/1` (`"met"` when none is) and counts the questions put to it, so a test can tell
  a result judged again from one read back. `set(:raise)` makes it raise.
  """

  @behaviour AshAgent.VerifyWith.Judge

  @key {__MODULE__, :verdict}
  @calls {__MODULE__, :calls}

  @doc "Sets the verdict the judge answers, or `:raise`."
  def set(verdict), do: :persistent_term.put(@key, verdict)

  @doc "Clears the verdict and the count."
  def reset do
    :persistent_term.erase(@key)
    :persistent_term.erase(@calls)
  end

  @doc "The criteria and evidence the judge was asked about, oldest first."
  def calls, do: :persistent_term.get(@calls, [])

  @impl true
  def verify(criterion, evidence, _opts) do
    :persistent_term.put(@calls, calls() ++ [{criterion, evidence}])

    case :persistent_term.get(@key, "met") do
      :raise -> raise ArgumentError, "SYNTHETIC: the judge broke"
      verdict -> {:ok, %{"verdict" => verdict, "reasons" => ["SYNTHETIC: judged #{verdict}"]}}
    end
  end
end
