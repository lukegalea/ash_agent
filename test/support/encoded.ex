# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Encoded do
  @moduledoc "Structs with a JSON form of their own (compiled before protocols are consolidated)."

  defmodule Shown do
    @moduledoc false
    @derive {Jason.Encoder, only: [:id]}
    defstruct [:id, :note]
  end

  defmodule Label do
    @moduledoc false
    defstruct [:label, :note]

    defimpl Jason.Encoder do
      def encode(%{label: label}, opts), do: Jason.Encode.string(label, opts)
    end
  end
end
