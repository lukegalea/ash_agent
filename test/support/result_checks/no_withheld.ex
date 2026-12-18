# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.ResultChecks.NoWithheld do
  @moduledoc """
  A deterministic result check for tests: a result naming a licence that starts with
  `"WITHHELD"` is refused, anything else passes. It reads the result as the model would,
  decoded: a list of records or one map.
  """

  @behaviour AshAgent.ResultCheck

  @impl true
  def check(result, _call, _opts) do
    if withheld?(result),
      do: {:reject, "a withheld licence is not shown"},
      else: :ok
  end

  defp withheld?(list) when is_list(list), do: Enum.any?(list, &withheld?/1)

  defp withheld?(%{} = map),
    do: Enum.any?(map, fn {_key, value} -> withheld?(value) end)

  defp withheld?(text) when is_binary(text), do: String.starts_with?(text, "WITHHELD")
  defp withheld?(_other), do: false
end
