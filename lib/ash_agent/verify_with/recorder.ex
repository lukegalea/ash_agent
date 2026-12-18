# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.VerifyWith.Recorder do
  @moduledoc """
  Where a verifier's entry is recorded (`AshAgent.VerifyWith`): a ledger row, a
  judgment, a disclosure record's annotation. The host owns the store.

  `record/2` receives the entry and where it was judged: the action input of a declared
  preparation (its actor, tenant and context are the caller's), or, for a tool result
  judged before a run's model reads it (`AshAgent.Run.ToolResult`), the run's tool
  context `%{actor: actor, tenant: tenant, context: context}`. Its return value is ignored
  and a raise is caught: recording never fails what it records. Telemetry is emitted
  either way.
  """

  @callback record(entry :: map(), source :: Ash.ActionInput.t() | map()) :: any()
end
