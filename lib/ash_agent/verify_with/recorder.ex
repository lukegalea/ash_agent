# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.VerifyWith.Recorder do
  @moduledoc """
  Where a verifier's entry is recorded (`AshAgent.VerifyWith`): a ledger row, a
  judgment, a disclosure record's annotation. The host owns the store.

  `record/2` receives the entry and the action input (its actor, tenant and context are
  the caller's). Its return value is ignored and a raise is caught: recording never
  fails the action. Telemetry is emitted either way.
  """

  @callback record(entry :: map(), input :: Ash.ActionInput.t()) :: any()
end
