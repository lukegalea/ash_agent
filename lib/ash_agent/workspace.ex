# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Workspace do
  @moduledoc """
  A Spark fragment for a workspace: the isolated checkout an agent run works in, and its
  lease. The package records the workspace; the host makes and removes the checkout
  itself, in its own code, and calls these actions to say what happened.

      defmodule MyClinic.Execution.Workspace do
        use Ash.Resource,
          domain: MyClinic.Execution,
          data_layer: AshPostgres.DataLayer,
          fragments: [AshAgent.Workspace]

        postgres do
          table "agent_workspaces"
          repo MyClinic.Repo
        end
      end

  ## What a workspace holds

  `mission_id` and `run_id` (the mission and the run it belongs to; both optional, neither a
  relationship), `path` (where the checkout is), `base` (the ref it was cut from),
  `branch`, `lease` (a token that fences a stale worker), `store_name` (a scratch data store made for
  it, when the host makes one), `status`, `ready_at` and `torn_down_at`.

  ## Lifecycle

  `creating → ready → torn_down`, or `creating → failed`. One way: a torn-down workspace is
  never made ready again, a new one is provisioned.

  ## Actions

    * `provision` (create): records a workspace as `:creating`.
    * `mark_ready` (update): `creating → ready`.
    * `mark_failed` (update): `creating → failed`, with the reason.
    * `tear_down` (update): `creating`, `ready` or `failed` `→ torn_down`. Refused on a
      workspace already torn down.

  ## What the fragment does not declare

  Tenancy, ownership, policies, the relationships to a mission and a run, and the `postgres`
  block. Who may provision or tear down a workspace is the host's decision.
  """

  use Spark.Dsl.Fragment, of: Ash.Resource

  actions do
    defaults [:read]

    create :provision do
      description "Record a workspace the host is making."
      accept [:mission_id, :run_id, :path, :base, :branch, :lease, :store_name]
    end

    update :mark_ready do
      description "The checkout is usable."
      accept []

      validate attribute_equals(:status, :creating),
        message: "only a workspace being created becomes ready"

      change set_attribute(:status, :ready)
      change set_attribute(:ready_at, &DateTime.utc_now/0)
    end

    update :mark_failed do
      description "The checkout could not be made."
      accept [:failure]

      validate attribute_equals(:status, :creating),
        message: "only a workspace being created can fail"

      change set_attribute(:status, :failed)
    end

    update :tear_down do
      description "The checkout is removed."
      accept []

      validate attribute_does_not_equal(:status, :torn_down),
        message: "the workspace is already torn down"

      change set_attribute(:status, :torn_down)
      change set_attribute(:torn_down_at, &DateTime.utc_now/0)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :mission_id, :uuid, public?: true
    attribute :run_id, :uuid, public?: true

    attribute :path, :string do
      allow_nil? false
      public? true
      constraints max_length: 1024
      description "Where the checkout is."
    end

    attribute :base, :string do
      public? true
      constraints max_length: 255
      description "The ref the checkout was cut from."
    end

    attribute :branch, :string do
      public? true
      constraints max_length: 255
    end

    attribute :lease, :string do
      public? true
      constraints max_length: 64
      description "A token that fences a worker holding a stale view of the workspace."
    end

    attribute :store_name, :string do
      public? true
      constraints max_length: 255
      description "A scratch data store made for the workspace, when the host makes one."
    end

    attribute :status, :atom do
      allow_nil? false
      public? true
      default :creating
      constraints one_of: [:creating, :ready, :failed, :torn_down]
    end

    attribute :failure, :string do
      public? true
      constraints max_length: 2000
    end

    attribute :ready_at, :utc_datetime_usec, public?: true
    attribute :torn_down_at, :utc_datetime_usec, public?: true

    create_timestamp :inserted_at, public?: true
  end
end
