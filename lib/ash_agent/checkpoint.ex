# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Checkpoint do
  @moduledoc """
  A Spark fragment for a run's checkpoints: the points a run can be understood or restarted
  from. A checkpoint is a row, numbered in order and never changed; a restart writes a new
  one, so the number of restarts is the count of `:restart` checkpoints.

      defmodule MyClinic.Execution.Checkpoint do
        use Ash.Resource,
          domain: MyClinic.Execution,
          data_layer: AshPostgres.DataLayer,
          fragments: [AshAgent.Checkpoint]

        postgres do
          table "agent_checkpoints"
          repo MyClinic.Repo
        end
      end

  ## What a checkpoint holds

  `run_id` and `seq` (unique together), `workspace_id`, `kind` (`:progress`, `:restart`,
  `:resume` or `:completion`) and seven fields that say where the run stood: `goal`,
  `acceptance`, `changes` (what it changed so far), `tests_run`, `failed_hypotheses`,
  `open_uncertainties` and `next_action`. The host fills them; the package does not read them.

  ## Actions

    * `record` (create): adds a checkpoint.

  There is no update and no destroy.

  ## What the fragment does not declare

  Tenancy, ownership, policies, the relationships and the `postgres` block.
  """

  use Spark.Dsl.Fragment, of: Ash.Resource

  actions do
    defaults [:read]

    create :record do
      description "Write a checkpoint."

      accept [
        :run_id,
        :seq,
        :workspace_id,
        :kind,
        :goal,
        :acceptance,
        :changes,
        :tests_run,
        :failed_hypotheses,
        :open_uncertainties,
        :next_action
      ]
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :run_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :seq, :integer do
      allow_nil? false
      public? true
      constraints min: 1
    end

    attribute :workspace_id, :uuid, public?: true

    attribute :kind, :atom do
      allow_nil? false
      public? true
      default :progress
      constraints one_of: [:progress, :restart, :resume, :completion]
    end

    attribute :goal, :string, public?: true
    attribute :acceptance, {:array, :map}, public?: true, allow_nil?: false, default: []
    attribute :changes, {:array, :map}, public?: true, allow_nil?: false, default: []
    attribute :tests_run, {:array, :map}, public?: true, allow_nil?: false, default: []
    attribute :failed_hypotheses, {:array, :string}, public?: true, allow_nil?: false, default: []

    attribute :open_uncertainties, {:array, :string},
      public?: true,
      allow_nil?: false,
      default: []

    attribute :next_action, :string, public?: true

    create_timestamp :recorded_at, public?: true
  end

  identities do
    identity :unique_seq, [:run_id, :seq]
  end
end
