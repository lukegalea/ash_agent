# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.AshAgent.InstallExecution do
    @shortdoc "Adds Workspace, ToolCall, Checkpoint and Objection resources to a host"

    @moduledoc """
    Writes the four execution resources into a host, each the matching fragment on the
    host's own base:

        mix ash_agent.install_execution --domain MyApp.Execution --repo MyApp.Repo \\
          --base MyApp.Resource --table-prefix exec_agent_

    | Module | Fragment | Table |
    |---|---|---|
    | `<domain>.Workspace` | `AshAgent.Workspace` | `<prefix>workspaces` |
    | `<domain>.ToolCall` | `AshAgent.ToolCall` | `<prefix>tool_calls` |
    | `<domain>.Checkpoint` | `AshAgent.Checkpoint` | `<prefix>checkpoints` |
    | `<domain>.Objection` | `AshAgent.Objection` | `<prefix>objections` |

    ## Options

      * `--domain` (required): the host's domain module; the resources are created under it
        and listed in its `resources` block when the domain exists.
      * `--repo` (required): the host's Ecto repo.
      * `--base`: a module that offers `use <base>, domain: ..., fragments: [...]`, the host's
        base resource. Without it the resources are plain `Ash.Resource` over
        `AshPostgres.DataLayer`.
      * `--table-prefix`: default `agent_`.

    A resource whose module already exists is left alone. The task writes no migration: run
    `mix ash.codegen` afterwards and review what it generates. It writes no policies either,
    and the base is where yours come from.
    """

    use Igniter.Mix.Task

    @resources [
      {Workspace, AshAgent.Workspace, "workspaces"},
      {ToolCall, AshAgent.ToolCall, "tool_calls"},
      {Checkpoint, AshAgent.Checkpoint, "checkpoints"},
      {Objection, AshAgent.Objection, "objections"}
    ]

    @impl Igniter.Mix.Task
    def info(_argv, _parent) do
      %Igniter.Mix.Task.Info{
        group: :ash_agent,
        schema: [domain: :string, repo: :string, base: :string, table_prefix: :string],
        defaults: [table_prefix: "agent_"],
        required: [:domain, :repo]
      }
    end

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      opts = igniter.args.options
      domain = Igniter.Project.Module.parse(opts[:domain])
      repo = Igniter.Project.Module.parse(opts[:repo])
      base = opts[:base] && Igniter.Project.Module.parse(opts[:base])

      Enum.reduce(@resources, igniter, fn {name, fragment, table}, igniter ->
        module = Module.concat(domain, name)
        contents = resource_source(domain, repo, base, fragment, opts[:table_prefix] <> table)

        igniter
        |> Igniter.Project.Module.create_module(module, contents)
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
else
  defmodule Mix.Tasks.AshAgent.InstallExecution do
    @shortdoc "Adds Workspace, ToolCall, Checkpoint and Objection resources to a host"

    @moduledoc "Needs igniter: add `{:igniter, \"~> 0.6\", only: [:dev]}` to the host's deps."

    use Mix.Task

    @impl Mix.Task
    def run(_argv) do
      Mix.shell().error("mix ash_agent.install_execution needs igniter in the host's deps.")
      exit({:shutdown, 1})
    end
  end
end
