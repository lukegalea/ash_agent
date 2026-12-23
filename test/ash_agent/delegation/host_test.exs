# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Delegation.HostTest do
  @moduledoc "What a host that delegates must declare, and what one that does not never sees."

  use ExUnit.Case, async: true

  import Spark.Test

  alias Ash.Resource.Info
  alias AshAgent.Delegation.Child
  alias Spark.Error.DslError

  describe "a run resource without the fragment" do
    test "has no column, action, identity or transition of it" do
      run = AshAgent.Test.Run
      refute Child.adopted?(run)

      for name <- [:parent_run_id, :root_run_id, :delegated_by_id, :delegation, :delegated],
          do: refute(Info.attribute(run, name))

      for name <- [:delegate, :hold_grant, :settle_grant], do: refute(Info.action(run, name))
      assert Enum.map(Info.identities(run), & &1.name) == [:unique_key, :continued_once]

      refute Enum.any?(
               AshStateMachine.Info.state_machine_transitions(run),
               &(&1.action == :claim_step and :cancelled in List.wrap(&1.to))
             )
    end

    test "answers every question about children with nothing to do" do
      run = struct(AshAgent.Test.Run, id: Ash.UUID.generate(), tool_call_count: 3)
      toolset = %AshAgent.Run.Toolset{}
      rule = fn _call, _context -> :ok end

      refute Child.child?(run)
      assert Child.narrow(toolset, run) == toolset
      assert Child.call_limit(run) == nil
      assert Child.calls_past_limit(run, []) == []
      assert Child.limited(rule, run, []) == rule
      assert Child.used(run, "tool_calls") == 3
      assert Child.outcome(run, %{target: "x"}, []) == nil
    end
  end

  describe "a run resource with the fragment" do
    test "must declare what delegate does" do
      error =
        assert_dsl_error %DslError{path: [:effects, :delegate]} do
          defmodule Elixir.AshAgent.Delegation.HostTest.NoEffects do
            use Ash.Resource,
              domain: nil,
              extensions: [AshAgent.Effects],
              fragments: [AshAgent.Run, AshAgent.Delegation]

            run do
              agent_version(AshAgent.Test.AgentVersion)
              step(AshAgent.Test.Delegating.Step)
              invocation(AshAgent.Test.Delegating.Invocation)
              runtime(AshAgent.Test.Runtime)
            end
          end
        end

      assert error.message =~ "must declare the effects of its delegate action"
    end

    test "cannot declare it as reaching outside" do
      error =
        assert_dsl_error %DslError{path: [:effects, :delegate]} do
          defmodule Elixir.AshAgent.Delegation.HostTest.OpenWorld do
            use Ash.Resource,
              domain: nil,
              extensions: [AshAgent.Effects],
              fragments: [AshAgent.Run, AshAgent.Delegation]

            run do
              agent_version(AshAgent.Test.AgentVersion)
              step(AshAgent.Test.Delegating.Step)
              invocation(AshAgent.Test.Delegating.Invocation)
              runtime(AshAgent.Test.Runtime)
            end

            effects do
              action :delegate,
                kind: :execute,
                destructive?: false,
                open_world?: true,
                idempotent?: true,
                intent: :execute
            end
          end
        end

      assert error.message =~ "open_world?: false"
    end
  end
end
