# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.AcceptRaceTest do
  @moduledoc "Acceptances of one completed run at once, on connections of their own."

  # Serial: its transactions commit and it empties the tables afterwards, and the scripted
  # model is one named process.
  use AshAgent.CommittedCase, async: false

  alias AshAgent.Run.Stepper
  alias AshAgent.Test.{Agents.CheckReader, Domain, ExecutionIdentity, Run, ScriptedModel}

  @agent "clinic.check_reader"

  setup do
    on_exit(&ExecutionIdentity.restore/0)
    nurse = %{id: "nurse-#{System.unique_integer([:positive])}"}
    ExecutionIdentity.grant_start(nurse.id, @agent)
    CheckReader |> Domain.register_agent!() |> Domain.publish_agent_version!(%{})
    ScriptedModel.script!([{:text, ~s({"missing": 0})}])
    %{nurse: nurse}
  end

  test "one is recorded, whole, and the others are refused", %{nurse: nurse} do
    run = Domain.start_run!(@agent, "SYNTHETIC", actor: nurse)
    assert {:ok, :completed} = Stepper.step(Run, run.id, actor: %{id: "machinery"})
    run = Domain.get_run!(run.id)

    outcomes =
      at_once(
        for n <- 1..6 do
          fn -> Domain.accept_run(run, "digest-#{n}", actor: %{id: "nurse-#{n}"}) end
        end
      )

    assert [{:ok, _}] = Enum.filter(outcomes, &match?({:ok, _}, &1))

    for {:error, error} <- outcomes,
        do: assert(%Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]} = error)

    accepted = Domain.get_run!(run.id)
    assert "digest-" <> n = accepted.accepted_digest
    assert accepted.accepted_by["id"] == "nurse-#{n}"
  end
end
