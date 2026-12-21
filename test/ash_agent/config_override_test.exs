# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.ConfigOverrideTest do
  @moduledoc """
  The package's configuration reads go through `ScopedEnv`, so a test sets them for its own
  process tree and runs async.
  """

  use ExUnit.Case, async: true

  alias AshAgent.OpenLineage

  test "a test's own emitter and facets provider are what the package reads, in its tasks too" do
    emitter = fn _event -> :ok end
    facets = fn _run -> %{} end
    ScopedEnv.Test.put_env(:ash_agent, :open_lineage, emitter)
    ScopedEnv.Test.put_env(:ash_agent, :open_lineage_run_facets, facets)

    assert OpenLineage.emitter() == emitter
    assert OpenLineage.configured?()
    assert OpenLineage.facets_provider() == facets
    assert Task.await(Task.async(&OpenLineage.emitter/0)) == emitter
  end

  test "a test that unsets the emitter sees none configured" do
    ScopedEnv.Test.delete_env(:ash_agent, :open_lineage)

    refute OpenLineage.configured?()
  end

  test "VerifyWith's settings come from a test's own override" do
    ScopedEnv.Test.put_env(:ash_agent, AshAgent.VerifyWith, threshold: 3)

    assert AshAgent.VerifyWith.config(:threshold) == 3
  end
end
