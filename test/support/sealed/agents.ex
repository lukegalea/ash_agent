# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Sealed.Agents do
  @moduledoc "The agents of `AshAgent.Test.Sealed.Run`: each declares a variable."

  defmodule Reader do
    @moduledoc false
    use AshAgent.Agent,
      key: "clinic.sealed_reader",
      instructions: "Read the checks of {{ward}} and say what is missing.",
      model_profile: "in_zone",
      tools: [
        {AshAgent.Test.CredentialCheck, :in_run},
        {AshAgent.Test.CredentialCheck, :record},
        {AshAgent.Test.CredentialCheck, :notify_board}
      ],
      limits: [
        max_steps: 12,
        max_tool_calls: 8,
        deadline: [hours: 1],
        token_budget: 10_000,
        max_repairs: 1
      ],
      output_type: :map
  end

  defmodule Lead do
    @moduledoc false
    use AshAgent.Agent,
      key: "clinic.sealed_lead",
      instructions: "Delegate what stands alone for {{ward}}.",
      model_profile: "in_zone",
      tools: [
        {AshAgent.Test.CredentialCheck, :in_run},
        {AshAgent.Test.CredentialCheck, :record},
        {AshAgent.Test.CredentialCheck, :notify_board},
        {AshAgent.Test.Sealed.Run, :delegate}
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
end
