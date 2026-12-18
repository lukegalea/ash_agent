# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.ResultChecks.Recorder do
  @moduledoc """
  A verifier recorder for tests (`AshAgent.VerifyWith.Recorder`): it sends the entry and
  where it came from to the process that judged, which in a run test is the test itself.
  """

  @behaviour AshAgent.VerifyWith.Recorder

  @impl true
  def record(entry, source), do: send(self(), {:verify_with_recorded, entry, source})
end
