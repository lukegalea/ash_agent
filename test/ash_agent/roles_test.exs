# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.RolesTest do
  use ExUnit.Case, async: true

  alias AshAgent.AgentVersion.Definition
  alias AshAgent.Roles

  defmodule Coder do
    use AshAgent.Roles.Agent, role: :coder, key: "clinic.role.coder", model_profile: "default"
  end

  defmodule Reviewer do
    use AshAgent.Roles.Agent,
      role: :reviewer,
      key: "clinic.role.reviewer",
      model_profile: "default",
      label: "Reviewer",
      limits: [
        max_steps: 2,
        max_tool_calls: 4,
        deadline: [hours: 1],
        token_budget: 5_000,
        max_repairs: 0
      ]
  end

  test "a role declared as an agent carries the role's instructions, variables and limits" do
    declaration = Coder.__agent__()

    assert declaration.key == "clinic.role.coder"
    assert declaration.instructions == Roles.instructions(:coder)
    assert Definition.variables(declaration.instructions) == Roles.variables(:coder)
    assert declaration.limits == Roles.limits(:coder)
    assert declaration.tools == []
    assert declaration.output_type == :string
    assert declaration.model_profile == "default"
    assert Coder.key() == "clinic.role.coder"
    assert Coder.role() == :coder
    assert {:ok, ^declaration} = AshAgent.Agent.declaration(Coder)
  end

  test "an option replaces the role's default" do
    declaration = Reviewer.__agent__()
    assert declaration.label == "Reviewer"
    assert declaration.limits[:max_steps] == 2
  end

  test "every role has limits and a coder may do more than the roles that only say" do
    for role <- Roles.roles(), do: assert(Keyword.keys(Roles.limits(role)) |> length() == 5)
    assert Roles.limits(:coder)[:max_steps] > Roles.limits(:reviewer)[:max_steps]
  end

  test "the declaration needs a key and a model profile" do
    assert_raise Spark.Options.ValidationError, fn ->
      Roles.declaration(__MODULE__, :coder, key: "k")
    end
  end
end
