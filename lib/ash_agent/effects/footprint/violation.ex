# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Effects.Footprint.Violation do
  @moduledoc """
  Raised by `AshAgent.Effects.Footprint.assert_within!/5` when an action wrote outside its
  declared and derived footprint.
  """

  defexception [:target, :writes]

  @impl true
  def message(%{target: {resource, action}, writes: writes}) do
    listed =
      Enum.map_join(writes, ", ", fn write -> "#{write.type} #{inspect(write.resource)}" end)

    "#{inspect(resource)}.#{action} wrote outside its footprint: #{listed}. " <>
      "Declare them with `edits` in its effects declaration, or pass the host's own machinery as `machinery:`."
  end
end
