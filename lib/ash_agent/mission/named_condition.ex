# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.NamedCondition do
  @moduledoc """
  The done-condition a mission names (`done_condition`), as a module.

  A mission holds the name as text, so a row whose module was renamed or removed still loads,
  lists and retires. It becomes a module only here, by finding it among the done-conditions
  the host lists for its missions:

      mission do
        execution_identity MyClinic.ExecutionIdentity
        done_conditions [MyClinic.Missions.Transcription, MyClinic.Missions.Audit]
      end

  Each listed module must implement the behaviour. The compiler warns of one that does not when
  it compiles the mission resource (`AshAgent.Mission.Verifiers.VerifyHost`); the warning is
  an error only with `--warnings-as-errors`. What refuses the name is the check made here, when it
  is used.

  A name that is not listed, or is blank, is refused when a mission is defined and when it is approved, and a
  host that lists none lets no mission name one. It is looked up again when a run's answer is
  checked: a name that is no longer listed, or whose module no longer implements
  `AshAgent.Mission.DoneCondition`, makes the verdict `insufficient`, so a person decides. No
  atom is made from a name.
  """

  alias AshAgent.Mission.{DoneCondition, Info}

  @doc "The module `name` stands for among the done-conditions `resource` lists, or why none does."
  @spec resolve(Ash.Resource.t(), String.t()) :: {:ok, module()} | {:error, String.t()}
  def resolve(resource, name) do
    if String.trim(shown(name)) == "",
      do: {:error, "is blank: name a done-condition the host lists, or leave it out for none"},
      else: listed(resource, name)
  end

  defp listed(resource, name) do
    case Enum.find(Info.done_conditions(resource), &(shown(&1) == shown(name))) do
      nil ->
        {:error, "#{shown(name)} is not one of the done-conditions the host lists for missions"}

      module ->
        if implements?(module),
          do: {:ok, module},
          else: {:error, "#{shown(name)} does not implement AshAgent.Mission.DoneCondition"}
    end
  end

  @doc "A done-condition's name as a person reads it: `\"MyClinic.Missions.Audit\"`."
  @spec shown(module() | String.t()) :: String.t()
  def shown(name), do: name |> to_string() |> String.replace_prefix("Elixir.", "")

  @doc "Whether `module` declares the behaviour, and has the one callback it requires."
  @spec implements?(module()) :: boolean()
  def implements?(module) do
    Code.ensure_loaded?(module) and function_exported?(module, :check, 4) and
      DoneCondition in (:attributes
                        |> module.module_info()
                        |> Keyword.get_values(:behaviour)
                        |> List.flatten())
  end
end
