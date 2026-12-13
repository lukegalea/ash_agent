# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Delegation.Refusal do
  @moduledoc false

  # A delegation that asks for something it may not have. It is a business refusal, so its
  # invocation fails once and is never tried again. The code is always the same one. The
  # reason, which may name what the model asked for, is kept where the arguments are, and the
  # model reads it as the call's result.

  alias AshAgent.BusinessError

  @spec new(String.t()) :: Exception.t()
  def new(reason),
    do: BusinessError.exception(code: "delegation_refused", reason: reason)

  @doc "Whether `error` is a write that matched no row: the row moved on since it was read."
  @spec stale?(term()) :: boolean()
  def stale?(%Ash.Error.Changes.StaleRecord{}), do: true
  def stale?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &stale?/1)
  def stale?(_error), do: false
end
