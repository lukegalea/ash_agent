# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.HostTest do
  @moduledoc false
  use ExUnit.Case, async: true

  import Spark.Test

  alias Spark.Error.DslError

  test "a mission resource must name its execution identity" do
    error =
      assert_dsl_error %DslError{path: [:mission, :execution_identity]} do
        defmodule Elixir.AshAgent.Mission.HostTest.NoIdentity do
          use Ash.Resource, domain: nil, fragments: [AshAgent.Mission]
        end
      end

    assert error.message =~ "AshAgent.ExecutionIdentity"
  end

  test "an invocation resource that names its run resource must wake the run" do
    error =
      assert_dsl_error %DslError{path: [:changes]} do
        defmodule Elixir.AshAgent.Mission.HostTest.NoWake do
          use Ash.Resource, domain: nil, fragments: [AshAgent.Invocation]

          invocation do
            execution_identity AshAgent.Test.ExecutionIdentity
            digest_key AshAgent.Test.DigestKey
            authority(AshAgent.Test.Authority)
            run AshAgent.Test.Run
          end
        end
      end

    assert error.message =~ "AshAgent.Run.Changes.Wake"
  end

  test "a run resource with missions must be the one its invocation resource names" do
    error =
      assert_dsl_error %DslError{path: [:run, :mission]} do
        defmodule Elixir.AshAgent.Mission.HostTest.NotNamedBack do
          use Ash.Resource, domain: nil, fragments: [AshAgent.Run]

          run do
            agent_version(AshAgent.Test.AgentVersion)
            step(AshAgent.Test.Step)
            invocation(AshAgent.Test.Invocation)
            runtime(AshAgent.Test.Runtime)
            mission(AshAgent.Test.Mission)
          end
        end
      end

    assert error.message =~ "write scope"
  end
end
