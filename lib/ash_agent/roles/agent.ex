# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Roles.Agent do
  @moduledoc """
  Declares one of the four roles (`AshAgent.Roles`) as an agent in code.

      defmodule MyClinic.Agents.Reviewer do
        use AshAgent.Roles.Agent,
          role: :reviewer,
          key: "clinic.role.reviewer",
          model_profile: "default"
      end

  The module is an agent module (`AshAgent.Agent`) whose instructions are
  `AshAgent.Roles.instructions(role)`, with their `{{variable}}` placeholders, and whose limits
  are `AshAgent.Roles.limits(role)`. A run, or a child started with `delegate`
  (`AshAgent.Delegation`), supplies the variables.

  Options: `role`, `key` and `model_profile` are required; `label`, `tools`, `limits` and
  `output_type` replace the role's defaults (no tools, a `:string` output). The module also
  gets `key/0` and `role/0`.
  """

  defmacro __using__(opts) do
    {role, opts} = Keyword.pop!(opts, :role)
    key = Keyword.fetch!(opts, :key)

    quote do
      @doc "This agent's declaration (`AshAgent.Agent`)."
      @spec __agent__() :: AshAgent.Agent.t()
      def __agent__, do: AshAgent.Roles.declaration(__MODULE__, unquote(role), unquote(opts))

      @doc "The agent's key."
      @spec key() :: String.t()
      def key, do: unquote(key)

      @doc "The role the agent plays."
      @spec role() :: AshAgent.Roles.role()
      def role, do: unquote(role)
    end
  end
end
