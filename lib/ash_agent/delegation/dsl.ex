# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Delegation.Dsl do
  @moduledoc """
  The extension the `AshAgent.Delegation` fragment brings with it. It adds no section: it is
  how the package knows that a run resource delegates, and it checks when the resource
  compiles that the host declared what `delegate` does.
  """

  use Spark.Dsl.Extension, sections: [], verifiers: [AshAgent.Delegation.Verifier]
end
