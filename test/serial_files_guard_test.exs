# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.SerialFilesGuardTest do
  # The checks are ScopedEnv.Guard.Case's (plain file reads, no database). Every list only
  # shrinks: make a file async, or move its write to ScopedEnv.Test, then delete its line.
  use ScopedEnv.Guard.Case,
    # Serial test files when the guard went in.
    serial_seed: ~w(
      test/ash_agent/agent_version_test.exs
      test/ash_agent/approval/posture_fragment_test.exs
      test/ash_agent/approval/posture_invocation_test.exs
      test/ash_agent/approval/posture_seam_test.exs
      test/ash_agent/delegation/authority_test.exs
      test/ash_agent/delegation/binding_test.exs
      test/ash_agent/delegation/concurrency_test.exs
      test/ash_agent/delegation/lifecycle_test.exs
      test/ash_agent/effects_footprint_test.exs
      test/ash_agent/evidence_fragment_test.exs
      test/ash_agent/execution_fragments_test.exs
      test/ash_agent/execution_source_test.exs
      test/ash_agent/governed_test.exs
      test/ash_agent/invocation_paths_test.exs
      test/ash_agent/invocation_reason_test.exs
      test/ash_agent/invocation_test.exs
      test/ash_agent/lock_order_test.exs
      test/ash_agent/mission/concurrency_test.exs
      test/ash_agent/mission/criterion_review_test.exs
      test/ash_agent/mission_access_test.exs
      test/ash_agent/mission_authority_test.exs
      test/ash_agent/mission_binding_test.exs
      test/ash_agent/mission_pins_test.exs
      test/ash_agent/mission_race_test.exs
      test/ash_agent/mission_test.exs
      test/ash_agent/open_lineage_test.exs
      test/ash_agent/open_telemetry_test.exs
      test/ash_agent/precheck_test.exs
      test/ash_agent/run/pause_test.exs
      test/ash_agent/run/prepare_messages_test.exs
      test/ash_agent/run/readings_test.exs
      test/ash_agent/run/tool_arguments_test.exs
      test/ash_agent/run/tool_result_test.exs
      test/ash_agent/run_test.exs
    ),
    # Async files that still write node-global state.
    global_write_allow: ~w(
      test/ash_agent/loop_test.exs
      test/ash_agent/program/program_test.exs
      test/ash_agent/verify_with_test.exs
    )
end
