# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Changes.Clear do
  @moduledoc """
  Empties `fields`, whether the host seals them or not (`AshAgent.Sealed`). `set_attribute/2`
  knows only an attribute, and a sealed field is none.
  """

  use Ash.Resource.Change

  alias AshAgent.Sealed

  @impl true
  def change(changeset, opts, context),
    do: Sealed.put_all(changeset, Map.new(opts[:fields], &{&1, nil}), context)
end
