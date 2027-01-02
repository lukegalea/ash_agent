# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Sealed.Error do
  @moduledoc """
  Stands for an exception that may quote content the host encrypts: `type` is the name of its
  module, and nothing else of it is kept.
  """

  @type t :: %__MODULE__{type: String.t()}

  defexception [:type]

  @impl Exception
  def message(%{type: type}), do: "#{type} (its message is left out: this host encrypts content)"
end
