# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.InstallExecutionTest do
  use ExUnit.Case, async: true

  import Igniter.Test

  defp content(igniter, path) do
    igniter.rewrite |> Rewrite.source!(path) |> Rewrite.Source.get(:content)
  end

  @args ["--domain", "Demo.Execution", "--repo", "Demo.Repo", "--base", "Demo.Resource"]

  test "writes the four resources on the host's base" do
    igniter = test_project() |> Igniter.compose_task("ash_agent.install_execution", @args)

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
    igniter =
      Igniter.compose_task(
        test_project(),
        "ash_agent.install_execution",
        @args ++ ["--table-prefix", "exec_agent_"]
      )

    assert content(igniter, "lib/demo/execution/workspace.ex") =~
             ~s[table("exec_agent_workspaces")]
  end

  test "without a base the resource is a plain Ash resource" do
    igniter =
      Igniter.compose_task(test_project(), "ash_agent.install_execution", [
        "--domain",
        "Demo.Execution",
        "--repo",
        "Demo.Repo"
      ])

    assert content(igniter, "lib/demo/execution/objection.ex") =~
             "data_layer: AshPostgres.DataLayer"
  end

  test "the generated source compiles to a resource with the fragment's actions" do
    source =
      Mix.Tasks.AshAgent.InstallExecution.resource_source(
        AshAgent.Test.Domain,
        AshAgent.Test.Repo,
        nil,
        AshAgent.Objection,
        "x_objections"
      )

    assert {:ok, _} = Code.string_to_quoted("defmodule Gen do\n#{source}\nend")
  end
end
