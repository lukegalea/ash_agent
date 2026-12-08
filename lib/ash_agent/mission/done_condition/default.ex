# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.DoneCondition.Default do
  @moduledoc """
  The done-condition a run resource gets when its `run` section names none: the staged
  check of `AshAgent.Mission.DoneCondition` with every default. Observed criteria are
  checked over the run's rows by `AshAcceptance.AgentRun.Criterion` when that module is
  loaded; no journeys run; judged criteria are `insufficient`, so a person decides them;
  and there is no self-check turn.
  """

  use AshAgent.Mission.DoneCondition
end
