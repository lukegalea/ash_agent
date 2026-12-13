# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Refusal do
  @moduledoc """
  Why an invocation was refused, in words: the messages of its `rejection_details`. Its
  `error_code` must be one of the fixed codes a refusal with words has, and quote none of them.
  """

  @codes ["delegation_refused", "invalid_arguments", "invalid_request", "not_permitted"]

  @spec why(Ash.Resource.record()) :: String.t()
  def why(%{error_code: code, rejection_details: %{"errors" => [_ | _] = errors}})
      when code in @codes,
      do: Enum.map_join(errors, "; ", & &1["message"])

  def why(row),
    do:
      raise(
        "no refusal with words: #{inspect(Map.take(row, [:status, :error_code, :rejection_details]))}"
      )
end
