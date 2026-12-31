# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Provide.NotProvided do
  @moduledoc """
  A need the target of an invocation declares, with no provider in scope (ADR 0101).

  The executor does not raise it. A refused invocation ends `failed` / `:denied` /
  `error_code: "not_provided"`, with this exception's message as the only entry of its
  `rejection_details["errors"]`.
  """

  defexception [:need, :target]

  @type t :: %__MODULE__{need: atom() | nil, target: String.t() | nil}

  @impl true
  def message(%__MODULE__{need: need, target: target}) do
    "need :#{need} of #{inspect(target)} is not provided outside :live"
  end
end
