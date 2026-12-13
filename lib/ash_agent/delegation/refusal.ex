# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Delegation.Refusal do
  @moduledoc false

  # A delegation that asks for something it may not have. It is a business refusal, so its
  # invocation fails once, is never tried again, and the model reads the code.

  alias AshAgent.BusinessError

  @spec new(String.t()) :: Exception.t()
  def new(reason),
    do:
      BusinessError.exception(
        code: String.slice("delegation_refused: " <> AshAgent.Storable.mark(reason), 0, 256)
      )

  @doc "Whether `error` is a write that matched no row: the row moved on since it was read."
  @spec stale?(term()) :: boolean()
  def stale?(%Ash.Error.Changes.StaleRecord{}), do: true
  def stale?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &stale?/1)
  def stale?(_error), do: false
end
