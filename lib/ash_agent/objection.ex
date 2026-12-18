# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Objection do
  @moduledoc """
  A Spark fragment for an objection: a gate's refusal or warning about something a run was
  about to do, kept as a row so a person can see what was raised and what became of it.

      defmodule MyClinic.Execution.Objection do
        use Ash.Resource,
          domain: MyClinic.Execution,
          data_layer: AshPostgres.DataLayer,
          fragments: [AshAgent.Objection]

        postgres do
          table "agent_objections"
          repo MyClinic.Repo
        end
      end

  ## What an objection holds

  `run_id`, `tool_call_id` (the call it was about, when there is one), `gate` (the name of the
  check that raised it), `severity` (`:nudge`, the run may go on, or `:block`, it may not),
  `path`, `reason`, `markers` (what the gate saw), `status` and the resolution.

  ## Lifecycle

  `open → heeded`, or `open → overridden`. A block is overridden only with a reason, by whoever
  the host lets; the package keeps who and why.

  ## Actions

    * `raise_objection` (create): records an open objection.
    * `heed` (update): the run changed course.
    * `override` (update): the objection was set aside. Needs `resolution_note`.

  ## What the fragment does not declare

  Tenancy, ownership, policies (who may override a block is the host's decision), the
  relationships and the `postgres` block.
  """

  use Spark.Dsl.Fragment, of: Ash.Resource

  actions do
    defaults [:read]

    create :raise_objection do
      description "Record an objection a gate raised."
      accept [:run_id, :tool_call_id, :gate, :severity, :path, :reason, :markers]
    end

    update :heed do
      description "The run changed course."
      accept [:resolved_by]
      validate attribute_equals(:status, :open), message: "the objection is already resolved"
      change set_attribute(:status, :heeded)
      change set_attribute(:resolved_at, &DateTime.utc_now/0)
    end

    update :override do
      description "The objection is set aside, with a reason."
      accept [:resolved_by, :resolution_note]
      validate attribute_equals(:status, :open), message: "the objection is already resolved"
      validate present(:resolution_note)
      change set_attribute(:status, :overridden)
      change set_attribute(:resolved_at, &DateTime.utc_now/0)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :run_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :tool_call_id, :uuid, public?: true

    attribute :gate, :string do
      allow_nil? false
      public? true
      constraints max_length: 255
    end

    attribute :severity, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:nudge, :block]
    end

    attribute :path, :string, public?: true, constraints: [max_length: 1024]
    attribute :reason, :string, public?: true, constraints: [max_length: 4000]
    attribute :markers, {:array, :string}, public?: true, allow_nil?: false, default: []

    attribute :status, :atom do
      allow_nil? false
      public? true
      default :open
      constraints one_of: [:open, :heeded, :overridden]
    end

    attribute :resolved_by, :string, public?: true, constraints: [max_length: 255]
    attribute :resolution_note, :string, public?: true, constraints: [max_length: 4000]
    attribute :resolved_at, :utc_datetime_usec, public?: true

    create_timestamp :raised_at, public?: true
  end
end
