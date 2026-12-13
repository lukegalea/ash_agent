# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Delegating.Agents do
  @moduledoc """
  The agents of the delegation tests.

    * `Lead` reads and writes checks, and delegates;
    * `Helper` reads and writes checks;
    * `Coordinator` only reads and delegates, so it may stand between the two levels;
    * `WritingCoordinator` delegates and writes, so it may not;
    * `ReviewedLead` delegates where a person confirms each delegation first;
    * `Reader` only reads (its version also holds `delegate`, which it is never given), and its instructions declare a variable.
  """

  defmodule Lead do
    @moduledoc false
    use AshAgent.Agent,
      key: "clinic.lead",
      instructions: "Keep the clinic's credential checks in order. Delegate what stands alone.",
      model_profile: "in_zone",
      tools: [
        {AshAgent.Test.CredentialCheck, :in_run},
        {AshAgent.Test.CredentialCheck, :record},
        {AshAgent.Test.CredentialCheck, :record_reviewed},
        {AshAgent.Test.CredentialCheck, :notify_board},
        {AshAgent.Test.Delegating.Run, :delegate}
      ],
      limits: [
        max_steps: 10,
        max_tool_calls: 20,
        deadline: [hours: 1],
        token_budget: 10_000,
        max_repairs: 1
      ],
      output_type: :string
  end

  defmodule ReviewedLead do
    @moduledoc false
    use AshAgent.Agent,
      key: "clinic.reviewed_lead",
      instructions: "Delegate what stands alone.",
      model_profile: "in_zone",
      tools: [
        {AshAgent.Test.CredentialCheck, :in_run},
        {AshAgent.Test.Delegating.ReviewedRun, :delegate}
      ],
      limits: [
        max_steps: 10,
        max_tool_calls: 20,
        deadline: [hours: 1],
        token_budget: 10_000,
        max_repairs: 1
      ],
      output_type: :string
  end

  defmodule Helper do
    @moduledoc false
    use AshAgent.Agent,
      key: "clinic.helper",
      instructions: "Do the one task you are given.",
      model_profile: "in_zone",
      tools: [
        {AshAgent.Test.CredentialCheck, :in_run},
        {AshAgent.Test.CredentialCheck, :record},
        {AshAgent.Test.CredentialCheck, :record_reviewed},
        {AshAgent.Test.CredentialCheck, :notify_board},
        {AshAgent.Test.CredentialCheck, :post_notice}
      ],
      limits: [
        max_steps: 6,
        max_tool_calls: 6,
        deadline: [minutes: 20],
        token_budget: 5_000,
        max_repairs: 1
      ],
      output_type: :string
  end

  defmodule Coordinator do
    @moduledoc false
    use AshAgent.Agent,
      key: "clinic.coordinator",
      instructions: "Split the reading between readers and join what they report.",
      model_profile: "in_zone",
      tools: [
        {AshAgent.Test.CredentialCheck, :in_run},
        {AshAgent.Test.Delegating.Run, :delegate}
      ],
      limits: [
        max_steps: 6,
        max_tool_calls: 10,
        deadline: [hours: 1],
        token_budget: 10_000,
        max_repairs: 1
      ],
      output_type: :string
  end

  defmodule WritingCoordinator do
    @moduledoc false
    use AshAgent.Agent,
      key: "clinic.writing_coordinator",
      instructions: "Split the work, and write what the others leave.",
      model_profile: "in_zone",
      tools: [
        {AshAgent.Test.CredentialCheck, :record},
        {AshAgent.Test.Delegating.Run, :delegate}
      ],
      limits: [
        max_steps: 6,
        max_tool_calls: 6,
        deadline: [hours: 1],
        token_budget: 10_000,
        max_repairs: 1
      ],
      output_type: :string
  end

  defmodule Reader do
    @moduledoc false
    use AshAgent.Agent,
      key: "clinic.reader",
      instructions: "Read the checks of {{ward}} and say what is there.",
      model_profile: "in_zone",
      tools: [
        {AshAgent.Test.CredentialCheck, :in_run},
        {AshAgent.Test.Delegating.Run, :delegate}
      ],
      limits: [
        max_steps: 6,
        max_tool_calls: 6,
        deadline: [hours: 1],
        token_budget: 10_000,
        max_repairs: 1
      ],
      output_type: :string
  end
end
