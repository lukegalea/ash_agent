# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.InstallTest do
  use ExUnit.Case, async: true

  import Igniter.Test

  @opts [domain: Demo.Execution, repo: Demo.Repo, base: Demo.Resource]

  defp install(opts), do: AshAgent.Install.execution_resources(test_project(), opts)

  defp content(igniter, path) do
    igniter.rewrite |> Rewrite.source!(path) |> Rewrite.Source.get(:content)
  end

  test "writes the four resources on the host's base" do
    igniter = install(@opts)

    for {file, fragment, table} <- [
          {"workspace", "AshAgent.Workspace", "agent_workspaces"},
          {"tool_call", "AshAgent.ToolCall", "agent_tool_calls"},
          {"checkpoint", "AshAgent.Checkpoint", "agent_checkpoints"},
          {"objection", "AshAgent.Objection", "agent_objections"}
        ] do
      content = content(igniter, "lib/demo/execution/#{file}.ex")
      assert content =~ "use Demo.Resource"
      assert content =~ "fragments: [#{fragment}]"
      assert content =~ ~s[table("#{table}")]
      assert content =~ "repo(Demo.Repo)"
    end
  end

  test "the table prefix is a choice" do
    igniter = install(@opts ++ [table_prefix: "exec_agent_"])

    assert content(igniter, "lib/demo/execution/workspace.ex") =~
             ~s[table("exec_agent_workspaces")]
  end

  test "without a base the resource is a plain Ash resource" do
    igniter = install(domain: Demo.Execution, repo: Demo.Repo)

    assert content(igniter, "lib/demo/execution/objection.ex") =~
             "data_layer: AshPostgres.DataLayer"
  end

  test "the package defines no mix task for it" do
    {:ok, modules} = :application.get_key(:ash_agent, :modules)
    refute Enum.any?(modules, &String.starts_with?(Atom.to_string(&1), "Elixir.Mix.Tasks."))
  end

  test "the generated source parses" do
    source =
      AshAgent.Install.resource_source(
        Demo.Execution,
        Demo.Repo,
        nil,
        AshAgent.Objection,
        "x_objections"
      )

    assert {:ok, _} = Code.string_to_quoted("defmodule Gen do\n#{source}\nend")
  end
end
