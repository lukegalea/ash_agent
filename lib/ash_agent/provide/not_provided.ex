# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Provide.NotProvided do
  @moduledoc """
  The typed refusal of ADR 0101's `provide` seam: a not-live invocation of a
  target whose effects declaration names a `need` no provider answers. The
  executor's `simulate` path records it as `failed` / `:denied` /
  `error_code: "not_provided"` (never raised out of the executor: every failure
  class lands in a governed state); hosts and drivers that want the typed
  struct build it from the recorded `rejection_details`. Outside `:live`, an
  unmet need refuses instead of touching the real resource; in `:live`,
  providers are not consulted.
  """

  defexception [:need, :target]

  @type t :: %__MODULE__{need: atom() | nil, target: String.t() | nil}

  @impl true
  def message(%__MODULE__{need: need, target: target}) do
    "need :#{need} of #{inspect(target)} is not provided outside :live"
  end
end
