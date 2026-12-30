# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.ToolCall do
  @moduledoc """
  A Spark fragment for the journal of a run's tool calls: one row for each call, numbered
  in order, never changed. It is what a person reads to see what an agent did in a
  workspace; the run's steps (`AshAgent.Step`) hold the conversation, this holds the calls.

      defmodule MyClinic.Execution.ToolCall do
        use Ash.Resource,
          domain: MyClinic.Execution,
          data_layer: AshPostgres.DataLayer,
          fragments: [AshAgent.ToolCall]

        postgres do
          table "agent_tool_calls"
          repo MyClinic.Repo
        end
      end

  ## What a tool call holds

  `run_id` and `seq` (unique together), `workspace_id` (when the call worked in one),
  `tool`, `args` and `result` (both `sensitive?`), `status` (`:ok`, `:error` or
  `:refused`: a call a gate or a scope turned away), `exit_code`, `duration_ms` and `paths`
  (the files the call read or wrote, as the host reports them, for a reader that shows what
  changed), and `digest_before` and `digest_after` (what the call changed, digested by the
  host before and after it ran, so a later edit can be checked against what this one left),
  and `symbols` (the code symbols an applied edit touched, see below).

  ## The symbols of an edit

  `symbols` lists what an applied edit touched, as selectors such as
  `ash:v0:MyClinic.Referrals.Referral#actions/accept`, so a review page can read a change set
  by symbol. The host's tool layer resolves them as it takes the digests.

    * `nil` means not recorded: the row is older than the field, the host does not write it,
      or the writer could not tell, or could not name what it touched. `[]` means the writer
      resolved them and the call touched none. A reader shows the two apart; `nil` never
      reads as "nothing changed".
    * It is what the writer claimed, not proof. The package does not check that a symbol
      exists, that the edit touched it, that the list is complete, or a selector's form.
    * At most 500 entries of at most 512 characters. More refuses the whole row, digests and
      all, so a writer with more leaves the field `nil` and never cuts the list: a cut list
      reads as a complete one.

  ## Actions

    * `record` (create): adds a row. The host's tool layer calls it as each call ends.

  There is no update and no destroy: the journal is append-only.

  ## What the fragment does not declare

  Tenancy, ownership, policies, the relationships and the `postgres` block. A host that
  encrypts content at rest seals `args` and `result`.
  """

  use Spark.Dsl.Fragment, of: Ash.Resource

  actions do
    defaults [:read]

    create :record do
      description "Journal one tool call."

      accept [
        :run_id,
        :seq,
        :workspace_id,
        :tool,
        :args,
        :result,
        :status,
        :exit_code,
        :duration_ms,
        :paths,
        :digest_before,
        :digest_after,
        :symbols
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
      description "The call's place in the run, from 1."
    end

    attribute :workspace_id, :uuid, public?: true

    attribute :tool, :string do
      allow_nil? false
      public? true
      constraints max_length: 255
    end

    attribute :args, :map do
      allow_nil? false
      public? true
      sensitive? true
      default %{}
    end

    attribute :result, :string do
      public? true
      sensitive? true
    end

    attribute :status, :atom do
      allow_nil? false
      public? true
      default :ok
      constraints one_of: [:ok, :error, :refused]
    end

    attribute :exit_code, :integer, public?: true
    attribute :duration_ms, :integer, public?: true, constraints: [min: 0]

    attribute :paths, {:array, :string} do
      allow_nil? false
      public? true
      default []
    end

    attribute :digest_before, :string do
      public? true
      constraints max_length: 128

      description """
      The digest of what the call read or changed before it ran, as the host takes it. Absent
      for a call that touched nothing. The package does not say how it is computed.
      """
    end

    attribute :digest_after, :string do
      public? true
      constraints max_length: 128
      description "The digest of the same thing after the call ran."
    end

    attribute :symbols, {:array, :string} do
      public? true
      constraints max_length: 500, items: [max_length: 512]

      description """
      The code symbols an applied edit touched, as the writer claims them (selectors such as
      `ash:v0:<Module>#<path>`). Nil when not recorded; empty when resolved and none was touched.
      """
    end

    create_timestamp :recorded_at, public?: true
  end

  identities do
    identity :unique_seq, [:run_id, :seq]
  end
end
