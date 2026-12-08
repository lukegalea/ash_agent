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
end
