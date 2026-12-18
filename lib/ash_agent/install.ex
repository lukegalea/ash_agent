# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

if Code.ensure_loaded?(Igniter) do
  defmodule AshAgent.Install do
    @moduledoc """
    Writes the four execution resources into a host with Igniter. The package defines no
    mix task of its own (the `mix ash_agent.*` names belong to another tool); a host calls
    `execution_resources/2` from its own `Igniter.Mix.Task`:

        defmodule Mix.Tasks.MyApp.InstallExecution do
          use Igniter.Mix.Task

          def info(_argv, _parent), do: %Igniter.Mix.Task.Info{group: :my_app}

          def igniter(igniter) do
            AshAgent.Install.execution_resources(igniter,
              domain: MyApp.Execution,
              repo: MyApp.Repo,
              base: MyApp.Resource,
              table_prefix: "agent_"
            )
          end
        end

    | Module | Fragment | Table |
    |---|---|---|
    | `<domain>.Workspace` | `AshAgent.Workspace` | `<prefix>workspaces` |
    | `<domain>.ToolCall` | `AshAgent.ToolCall` | `<prefix>tool_calls` |
    | `<domain>.Checkpoint` | `AshAgent.Checkpoint` | `<prefix>checkpoints` |
    | `<domain>.Objection` | `AshAgent.Objection` | `<prefix>objections` |

    ## Options

      * `:domain` (required): the host's domain module. The resources are created under it
        and listed in its `resources` block when the domain exists.
      * `:repo` (required): the host's Ecto repo.
      * `:base`: a module that offers `use <base>, domain: ..., fragments: [...]`, the host's
        base resource. Without it the resources are plain `Ash.Resource` over
        `AshPostgres.DataLayer`.
      * `:table_prefix`: default `"agent_"`.

    A resource whose module already exists is left alone. No migration is written: run
    `mix ash.codegen` afterwards and review it. No policies either; the base is where yours
    come from.
    """

    @resources [
      {Workspace, AshAgent.Workspace, "workspaces"},
      {ToolCall, AshAgent.ToolCall, "tool_calls"},
      {Checkpoint, AshAgent.Checkpoint, "checkpoints"},
      {Objection, AshAgent.Objection, "objections"}
    ]

    @doc "Adds the four resources to `igniter`. See the module documentation."
    @spec execution_resources(Igniter.t(), keyword()) :: Igniter.t()
    def execution_resources(igniter, opts) do
      domain = Keyword.fetch!(opts, :domain)
      repo = Keyword.fetch!(opts, :repo)
      base = Keyword.get(opts, :base)
      prefix = Keyword.get(opts, :table_prefix, "agent_")

      Enum.reduce(@resources, igniter, fn {name, fragment, table}, igniter ->
        module = Module.concat(domain, name)

        igniter
        |> Igniter.Project.Module.create_module(
          module,
          resource_source(domain, repo, base, fragment, prefix <> table)
        )
        |> Ash.Domain.Igniter.add_resource_reference(domain, module)
      end)
    end

    @doc false
    def resource_source(domain, repo, base, fragment, table) do
      header =
        case base do
          nil ->
            """
            use Ash.Resource,
              domain: #{inspect(domain)},
              data_layer: AshPostgres.DataLayer,
              fragments: [#{inspect(fragment)}]
            """

          base ->
            """
            use #{inspect(base)},
              domain: #{inspect(domain)},
              fragments: [#{inspect(fragment)}]
            """
        end

      """
      @moduledoc "The #{inspect(fragment)} fragment on this application's base."

      #{header}
      postgres do
        table #{inspect(table)}
        repo #{inspect(repo)}
      end
      """
    end
  end
end
