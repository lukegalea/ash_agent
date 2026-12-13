# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Delegation.Order do
  @moduledoc false

  # What `delegate` checked, handed to the child's `start` in the changeset context
  # (`AshAgent.Delegation.Changes.Narrow`): the parent run and its version as read, the
  # invocation that runs the delegation, the version of the child's agent that call is bound to
  # (`AshAgent.Delegation.Binding`), the parent's tools that were asked for (as
  # `AshAgent.Run.Toolset` builds them) and the amounts asked of each meter. No input of any
  # action sets it.

  @enforce_keys [:parent, :version, :invocation, :agent_version_id, :tools, :asked, :write_scope]
  defstruct @enforce_keys
end
