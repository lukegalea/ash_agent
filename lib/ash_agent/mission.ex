# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission do
  @moduledoc """
  A Spark fragment for a mission: the goal-bound unit of agent work. A mission binds a goal
  held as acceptance criteria, an envelope, a write scope and an agent version, and a
  person approves it. A run started under a mission (`AshAgent.Run`'s `start` with
  `mission_id`) is done when its done-condition finds the criteria met, not when its answer
  casts (`AshAgent.Mission.DoneCondition`).

      defmodule MyClinic.Execution.Mission do
        use Ash.Resource,
          domain: MyClinic.Execution,
          data_layer: AshPostgres.DataLayer,
          fragments: [AshAgent.Mission]

        postgres do
          table "agent_missions"
          repo MyClinic.Repo
        end

        mission do
          execution_identity MyClinic.ExecutionIdentity
        end
      end

  The host names it in its run resource's `run` section (`mission MyClinic.Execution.Mission`).

  ## What a mission holds

  | Field | Content |
  |---|---|
  | goal | `goal_item` (the acceptance item's id) and `goal_version`, the `criteria` themselves as data, and `criteria_lock`, the digest of the criteria's lock entries as the host's acceptance tooling computes it |
  | envelope | `max_prompt_tokens`, `max_output_tokens` and `max_tool_calls`, which all the mission's runs share (`AshAgent.Mission.Account`; `max_prompt_tokens` does not count what a provider read from its cache), and `deadline` (seconds from each run's start). A meter is checked when a step is claimed, so a spent meter stops the next model call, not the current one: one call can overshoot it by that call's tokens or tool calls |
  | write scope | `write_scope`: what a run of the mission may call or change, `%{"actions" => [...], "paths" => [...]}` (`AshAgent.Mission.Scope`). One that names no action allows none |
  | admitted agents | `admitted_agents`: the agents its runs may delegate to, each a key with an optional pinned version (`AshAgent.Mission.Admission`). `nil` admits any published agent, `[]` none |
  | done condition | `done_condition`: the name of the `AshAgent.Mission.DoneCondition` module this mission's runs are decided by, one the host lists in `done_conditions` (`AshAgent.Mission.NamedCondition`); the run resource's when unset |
  | agent version | `agent_key` and `agent_version_id`: the version every run of the mission pins |
  | subject | `subject_type` and `subject_id`: the record the mission is about, as a run's |
  | pins | `code_revision`, `policy_version` and `evaluator_suite`, recorded by `approve` from the host's `pins` module (`AshAgent.Mission.Pins`) |
  | approval | `approved_by`, `approved_at` and `approval_digest` (`AshAgent.Mission.Approval`) |

  A criterion is a map with string keys and at least an `"id"`. One with an `"observe"`
  list is checked deterministically over what the run recorded; one without is judged
  (`AshAgent.Mission.DoneCondition`). The package reads no other field of it.

  ## Lifecycle

  `define` writes a `:draft`. `approve` is a person's act over the digest they were shown,
  and makes it `:approved`. `revise` changes the goal, the lock or the envelope; a change
  to what the approval bound returns it to `:draft`. The write scope, the admitted agents,
  the done-condition and the agent version have no action that changes them: a mission that
  needs others is a new mission. The approval binds them too (`AshAgent.Mission.Approval`), so a host action
  that changed them would leave the approval stale. `retire`
  ends it: no run starts under a retired mission.

  A run starts under a mission, and goes on, only while its approval holds
  (`AshAgent.Mission.Authority`). Retiring a mission, or revising what its approval bound,
  stops its runs at their next call; a call already executing finishes and is recorded.

  ## Delegation

  A run of the mission may start children with `delegate` (`AshAgent.Delegation`). Each child
  stands on the mission's approval, is held to a scope inside its write scope, and draws on its
  envelope through its parent, whatever agent it runs. `admitted_agents` bounds which agents
  those are: `delegate` refuses an agent the root run's mission does not admit, or a version
  other than the one it pins, for a child and for a child's child alike. A host that offers a
  person or a model the agents to delegate to asks `admits?/3` first. A mission that sets no
  list bounds nothing, as before the list existed.

  ## Durability

  A mission is a row, and every verdict its done-condition reaches is recorded on the run
  before the run is moved on it (`AshAgent.Run`'s `verdict`), so a run under a mission
  resumes from its journal after a restart as any run does. `durable?` is the host's
  marker for missions it schedules on durable workers; the package records it and does
  not read it.

  ## What the fragment does not declare

  A primary key's companions (tenancy, ownership), policies (who may define, approve,
  revise or retire a mission is the host's decision), triggers, encryption and the
  `postgres` block.
  """

  use Spark.Dsl.Fragment,
    of: Ash.Resource,
    extensions: [AshAgent.Mission.Dsl]

  @goal [:goal_item, :goal_version, :criteria, :criteria_lock]
  @envelope [:max_prompt_tokens, :max_output_tokens, :max_tool_calls, :deadline]

  @doc """
  Whether a run of `mission` may delegate to the agent `agent_key` at the version
  `version_id`: the one a `delegate` call would start, the agent's published version
  (`AshAgent.Delegation.Binding`). Pure: it reads only `admitted_agents`
  (`AshAgent.Mission.Admission.admits?/3`), not whether the mission is approved. A list a
  person could not approve admits no agent.

  `nil` for the mission means a run that works under none, which any published agent is open
  to. It does not mean a mission that could not be loaded: a run whose mission was deleted
  after it started is not approved at all (`AshAgent.Mission.Authority`), so do not pass the
  `nil` of a failed read here. Ask `AshAgent.Mission.Authority.admitted_agents/2` for a run's
  list as the machinery resolves it.

      iex> AshAgent.Mission.admits?(%{admitted_agents: nil}, "clinic.reader", nil)
      true

      iex> AshAgent.Mission.admits?(%{admitted_agents: []}, "clinic.reader", nil)
      false

      iex> AshAgent.Mission.admits?(%{admitted_agents: [%{"key" => "clinic.reader"}]}, "clinic.reader", nil)
      true

      iex> pinned = %{admitted_agents: [%{"key" => "clinic.reader", "version_id" => "8b0c5d4e-0000-4000-8000-000000000001"}]}
      iex> AshAgent.Mission.admits?(pinned, "clinic.reader", "8b0c5d4e-0000-4000-8000-000000000002")
      false
  """
  @spec admits?(map() | nil, String.t(), Ash.UUID.t() | nil) :: boolean()
  def admits?(nil, _agent_key, _version_id), do: true

  def admits?(mission, agent_key, version_id),
    do:
      AshAgent.Mission.Admission.admits?(
        Map.get(mission, :admitted_agents),
        agent_key,
        version_id
      )

  actions do
    defaults [:read]

    create :define do
      description "Write a mission as a draft, for a person to approve."

      accept @goal ++
               @envelope ++
               [
                 :mission_key,
                 :write_scope,
                 :admitted_agents,
                 :agent_key,
                 :agent_version_id,
                 :subject_type,
                 :subject_id,
                 :durable?,
                 :done_condition
               ]

      validate attribute_does_not_equal(:criteria, []),
        message: "a mission without a goal is not a mission"

      validate AshAgent.Mission.Validations.WriteScope
      validate AshAgent.Mission.Validations.AdmittedAgents
      validate AshAgent.Mission.Validations.DoneCondition
      change AshAgent.Mission.Changes.AdmittedAgents
    end

    update :revise do
      description """
      Change the goal, the criteria lock or the envelope. A change to what an approval bound
      returns the mission to draft.
      """

      accept @goal ++ @envelope
      require_atomic? false

      validate attribute_does_not_equal(:status, :retired)

      validate attribute_does_not_equal(:criteria, []),
        message: "a mission without a goal is not a mission"

      change AshAgent.Mission.Changes.Revise
    end

    update :approve do
      description "A person approves the mission, binding the digest they were shown."
      accept []
      require_atomic? false

      argument :digest, :string do
        description "The digest of the mission as it was shown (`AshAgent.Mission.Approval.digest/1`)."
        allow_nil? false
        constraints max_length: 64
      end

      validate attribute_does_not_equal(:status, :retired)
      validate AshAgent.Mission.Validations.WriteScope
      validate AshAgent.Mission.Validations.AdmittedAgents
      validate AshAgent.Mission.Validations.DoneCondition
      change AshAgent.Mission.Changes.Approve
    end

    update :count_run do
      description """
      Count a run that starts under the mission, refused when another was counted since the
      mission was read. The package's own write.
      """

      accept []
      require_atomic? false
      change optimistic_lock(:runs_started)
    end

    update :retire do
      description "End the mission: no run starts under it again, and its runs stop at their next call."
      accept []
      # A change a host attaches to every update (an audit log, say) need not be atomic.
      require_atomic? false

      change set_attribute(:status, :retired)
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :mission_key, :string do
      allow_nil? false
      public? true
      constraints max_length: 512
      default &AshAgent.Mission.Approval.new_key/0
      description "The mission's stable key, unique per tenant."
    end

    attribute :status, :atom do
      allow_nil? false
      public? true
      default :draft
      constraints one_of: [:draft, :approved, :retired]
    end

    attribute :goal_item, :string do
      allow_nil? false
      public? true
      constraints max_length: 512
      description "The acceptance item the mission's goal is."
    end

    attribute :goal_version, :integer do
      public? true
      constraints min: 1
      description "The version of the acceptance item, when it has one."
    end

    attribute :criteria, {:array, :map} do
      allow_nil? false
      public? true
      default []

      description """
      The goal's acceptance criteria, as data with string keys: each has an `"id"`, and one
      checked deterministically has an `"observe"` list.
      """
    end

    attribute :criteria_lock, :string do
      allow_nil? false
      public? true
      constraints max_length: 256

      description "The digest of the criteria's lock entries, as the host's acceptance tooling computes it."
    end

    attribute :max_prompt_tokens, :integer do
      public? true
      constraints min: 1
      description "Prompt tokens the mission's runs may spend between them."
    end

    attribute :max_output_tokens, :integer do
      public? true
      constraints min: 1
      description "Output tokens the mission's runs may spend between them."
    end

    attribute :max_tool_calls, :integer do
      public? true
      constraints min: 1
      description "Tool calls the mission's runs may make between them."
    end

    attribute :deadline, :integer do
      public? true
      constraints min: 1
      description "Seconds a run of the mission has, from its start."
    end

    attribute :write_scope, :map do
      allow_nil? false
      public? true
      default %{}

      description """
      What a run of the mission may call or change:
      `%{"actions" => ["Resource.action", ...], "paths" => [glob, ...]}`. Fixed once the
      mission is defined. See `AshAgent.Mission.Scope`.
      """
    end

    attribute :done_condition, :string do
      public? true
      # A blank name is kept as one, so that it is refused and does not read as none.
      constraints max_length: 512, allow_empty?: true

      description """
      The name of the `AshAgent.Mission.DoneCondition` module that decides this mission's runs,
      one the host lists in `done_conditions`; the run resource's `done_condition` decides them
      when unset. Kept as text and looked up when used, so a name whose module is gone still
      loads. Fixed once the mission is defined, and bound by the approval. See
      `AshAgent.Mission.NamedCondition`.
      """
    end

    attribute :admitted_agents, {:array, :map} do
      public? true

      description """
      The agents a run of the mission, or a child of one, may delegate to:
      `[%{"key" => agent_key}, %{"key" => agent_key, "version_id" => id}, ...]`, an entry
      with a `"version_id"` admitting that version alone. `nil` admits any published agent and
      `[]` none. Fixed once the mission is defined. See `AshAgent.Mission.Admission`.
      """
    end

    attribute :agent_key, :string do
      allow_nil? false
      public? true
      constraints max_length: 255
    end

    attribute :agent_version_id, :uuid do
      allow_nil? false
      public? true
      description "The agent version every run of the mission pins."
    end

    attribute :subject_type, :string do
      public? true
      constraints max_length: 255
      description "The resource of the record the mission is about, as its module name."
    end

    attribute :subject_id, :string do
      public? true
      constraints max_length: 255
    end

    attribute :durable?, :boolean do
      allow_nil? false
      public? true
      default true

      description "Whether the host schedules the mission's runs on durable workers. Recorded, not read."
    end

    attribute :runs_started, :integer do
      allow_nil? false
      public? true
      default 0
      writable? false
      description "How many runs drew on the mission's envelope (`AshAgent.Mission.Account`)."
    end

    attribute :code_revision, :string do
      public? true
      constraints max_length: 256

      description "The code revision the approval was given over, as the host's `pins` module said. `nil` when it did not say."
    end

    attribute :policy_version, :string do
      public? true
      constraints max_length: 256

      description "The version of the policies calls are authorized under, as the host's `pins` module said."
    end

    attribute :evaluator_suite, :string do
      public? true
      constraints max_length: 256

      description "The version of the evaluator suite the criteria are checked with, as the host's `pins` module said."
    end

    attribute :approved_by, :map do
      public? true

      description "The person who approved the mission: their principal (`AshAgent.ExecutionIdentity`), with string keys."
    end

    attribute :approved_at, :utc_datetime_usec, public?: true

    attribute :approval_digest, :string do
      public? true
      constraints max_length: 64
      description "The digest the approval bound (`AshAgent.Mission.Approval.digest/1`)."
    end
  end

  identities do
    identity :unique_key, [:mission_key]
  end
end
