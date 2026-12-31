# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Effects do
  @effect %Spark.Dsl.Entity{
    name: :action,
    describe: """
    Declares what one action of this resource does to the world.
    """,
    examples: [
      """
      action :activate_credential,
        kind: :edit,
        destructive?: false,
        idempotent?: true,
        open_world?: true,
        approval: :four_eyes,
        approver_role: :credentialing_committee,
        approval_expires_in: [days: 3],
        intent: :execute,
        reconcile_with: :lookup_activation,
        preconditions: [:clinician_id]
      """,
      "action :read, kind: :read, read_only?: true, open_world?: false, intent: :inspect"
    ],
    target: AshAgent.Effects.Effect,
    args: [:name],
    identifier: :name,
    schema: [
      name: [
        type: :atom,
        required: true,
        doc: "The name of the action this declaration describes."
      ],
      kind: [
        type: {:one_of, AshAgent.Effects.Effect.kinds()},
        required: true,
        doc: """
        The ACP tool kind: `:read`, `:edit`, `:delete`, `:move`, `:search`, `:execute`, `:think`, `:fetch`,
        `:switch_mode` or `:other`. Always stated, never derived from the hints.
        """
      ],
      read_only?: [
        type: :boolean,
        default: false,
        doc: """
        MCP `readOnlyHint`: the action does not modify its environment. Accepted only on an Ash `:read` action.
        """
      ],
      destructive?: [
        type: :boolean,
        default: true,
        doc:
          "MCP `destructiveHint`: the action may destroy or overwrite something, not only add to it."
      ],
      idempotent?: [
        type: :boolean,
        default: false,
        doc: "MCP `idempotentHint`: running it again with the same input has no further effect."
      ],
      open_world?: [
        type: :boolean,
        default: true,
        doc: "MCP `openWorldHint`: the action reaches outside this application's own data."
      ],
      approval: [
        type: {:one_of, AshAgent.Effects.Effect.approvals()},
        default: :none,
        doc: """
        `:none` runs it without asking; `:confirm` asks before it runs; `:four_eyes` needs a second person, who
        is not the one asking, from `approver_role`. Which person decides is the approval posture in force
        (`AshAgent.Approval.Posture`), except for `:none` and `:confirm`, which no posture changes.
        """
      ],
      approver_role: [
        type: :atom,
        doc: "The role whose holders may approve it. Required with `approval: :four_eyes`."
      ],
      posture_floor?: [
        type: :boolean,
        default: false,
        doc: """
        Keeps `approval: :four_eyes` at `:standard` behaviour under every posture (`AshAgent.Approval.Posture`):
        another holder of the approver role approves, the requester excluded, always. Accepted only with
        `approval: :four_eyes`.
        """
      ],
      asks_when_tainted?: [
        type: :boolean,
        default: false,
        doc:
          "A run that has read from outside (`tainted?`) asks a person before this effect, although it is declared `approval: :none`."
      ],
      changes_access?: [
        type: :boolean,
        default: false,
        doc: """
        The action changes who may do what: a grant, a role or a privilege. A mission cannot be approved
        with it in its write scope, and a call to it under a mission is refused as outside the scope
        (`AshAgent.Mission.Scope`), whatever the scope says. Not accepted on a read-only action.
        """
      ],
      migration?: [
        type: :boolean,
        default: false,
        doc: """
        The action changes a schema or moves data in bulk. It must declare an `approval` other than
        `:none`, so a person is asked for each call, under a mission or not.
        """
      ],
      approval_expires_in: [
        type: :keyword_list,
        keys: [
          days: [type: :pos_integer],
          hours: [type: :pos_integer],
          minutes: [type: :pos_integer]
        ],
        doc: "How long an approval stays valid, as a duration keyword list such as `[days: 3]`."
      ],
      intent: [
        type: {:one_of, AshAgent.Effects.Effect.intents()},
        doc: "What the action is for: `:inspect`, `:propose`, `:approve`, `:test` or `:execute`."
      ],
      reconcile_with: [
        type: :atom,
        doc: """
        An action on this resource that finds out whether an outside effect happened, used when the outcome of a
        call is unknown.
        """
      ],
      preconditions: [
        type: {:list, :atom},
        default: [],
        doc: """
        Inputs of the action that name records whose state must not change between approval and execution.
        """
      ],
      needs: [
        type: {:list, {:one_of, AshAgent.Effects.Effect.needs()}},
        default: [],
        doc: """
        The outside resources the action touches, from the closed set `AshAgent.Effects.Effect.needs/0`:
        `:clock` reads wall or monotonic time; `:random` draws randomness; `:http` reaches a provider
        transport; `:llm` calls a model; `:fs` touches files outside the data layer; `:tasks` enqueues jobs or
        starts processes outside the action's transaction. The data layer is the application's own state and
        is not a need. Outside `:live`, an unmet need refuses (`AshAgent.Provide.NotProvided`) instead of
        touching the resource.
        """
      ],
      fails: [
        type: {:list, :atom},
        default: [],
        doc: """
        The exception modules (each defining `exception/1`) the action may raise; Ash error classes qualify.
        """
      ],
      edits: [
        type:
          {:list, {:tuple, [:atom, {:list, {:one_of, AshAgent.Effects.Effect.write_types()}}]}},
        default: [],
        doc: """
        The write footprint beyond what `AshAgent.Effects.Footprint` derives: resources, each with the action
        types (`:create`, `:update`, `:destroy`) the action may run on it, as in
        `edits: [{MyClinic.Referral, [:update]}]`. Declare what change modules, hooks and generic action
        implementations write through other actions. It describes the code; it is never a permission, and a
        write outside it is reported, never refused.
        """
      ],
      result_checks: [
        type: {:list, {:or, [:atom, {:tuple, [:atom, :keyword_list]}]}},
        default: [],
        doc: """
        Deterministic checks (`AshAgent.ResultCheck`, a module or `{module, opts}`) every result of this action
        passes before an agent run's model reads it. A check that refuses, raises or gives no ruling withholds the
        result, and the model reads why instead (`AshAgent.Run.ToolResult`).
        """
      ],
      verify_with: [
        type: :keyword_list,
        keys: [
          question: [type: :string, required: true, doc: "The claim the result must support."],
          id: [type: :string, doc: "The criterion id. Default `<resource>.<action>.verify`."],
          version: [type: :pos_integer, default: 1, doc: "The criterion version."],
          against: [
            type: {:list, :atom},
            default: [],
            doc: "Inputs of the call the claim is judged against."
          ],
          on_low: [
            type: {:one_of, [:record, :reject, :flag]},
            default: :record,
            doc: """
            What a verdict other than `met` does: `:record` passes the result; `:flag` shows the verdict beside it;
            `:reject` withholds it.
            """
          ],
          judge: [
            type: :atom,
            doc:
              "An `AshAgent.VerifyWith.Judge`. Default from config, else `AshAgent.VerifyWith.AcceptanceJudge`."
          ],
          judge_opts: [type: :keyword_list, default: [], doc: "Passed to the judge."],
          recorder: [
            type: :atom,
            doc: "An `AshAgent.VerifyWith.Recorder`. Default from config, else none."
          ]
        ],
        doc: """
        A verifier question (`AshAgent.VerifyWith`) judged over every result of this action, after its result checks
        pass and before an agent run's model reads it (`AshAgent.Run.ToolResult`).
        """
      ]
    ]
  }

  @effects %Spark.Dsl.Section{
    name: :effects,
    describe: """
    What this resource's actions do to the world, in MCP's tool-annotation vocabulary plus an ACP tool kind,
    approval, intent and reconciliation. This declaration is authoritative: hints read from anywhere else, such as
    a foreign MCP server, never relax it.
    """,
    entities: [@effect]
  }

  @moduledoc """
  A Spark extension for resources: declares, per action, what the action does to the world.

  Callers read the declaration instead of classifying actions themselves: whether an action only reads, whether it
  reaches outside the application, whether it is safe to repeat, whether it needs approval and from whom, and how to
  find out what happened when a call's outcome is lost.

  ```elixir
  defmodule MyClinic.Credential do
    use Ash.Resource, extensions: [AshAgent.Effects]

    effects do
      action :read, kind: :read, read_only?: true, open_world?: false, intent: :inspect

      action :activate,
        kind: :edit,
        destructive?: false,
        idempotent?: true,
        approval: :four_eyes,
        approver_role: :credentialing_committee,
        reconcile_with: :lookup_activation,
        needs: [:http],
        fails: [MyApp.Error.ProviderDown]
    end
  end
  ```

  ## Verification at compile time

    * every declaration names an action of the resource, at most once;
    * `read_only?: true` is accepted only on an Ash `:read` action, because "read-only" is a fact about the action's
      type, not a hint someone may get wrong;
    * `approval: :four_eyes` names an `approver_role`, `approver_role` and `approval_expires_in` appear only
      with an approval, `posture_floor?: true` appears only with `approval: :four_eyes`, and
      `asks_when_tainted?: true` appears only with `approval: :none`;
    * `migration?: true` needs an `approval` other than `:none`, and `changes_access?: true` is not accepted
      with `read_only?: true`;
    * `reconcile_with` names a `:read` or generic action of the resource;
    * `edits` names Ash resources that have an action of each type listed, each resource once;
    * `preconditions` name arguments or accepted attributes of the action;
    * `needs` come from the closed set, and a `read_only?` action never needs `:tasks` (`:fs` is legal — reading files does not modify the environment);
    * `fails` names modules that define `exception/1`.

  `AshAgent.Effects.Domain` checks, on a domain, that the actions it exposes as tools are declared.

  Read declarations with `AshAgent.Effects.Info`.

  #{Spark.Dsl.Extension.doc_index([@effects])}

  #{Spark.Dsl.Extension.doc([@effects])}
  """

  use Spark.Dsl.Extension,
    sections: [@effects],
    verifiers: [AshAgent.Effects.Verifiers.VerifyDeclarations]
end
