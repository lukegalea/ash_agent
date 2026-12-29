# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Invocation.Dsl do
  @section %Spark.Dsl.Section{
    name: :invocation,
    describe: """
    What the host supplies to the `AshAgent.Invocation` fragment: who an invocation runs as, the key its
    argument digest is taken under, who decides its approvals, and how often a transiently failing row
    is tried.
    """,
    examples: [
      """
      invocation do
        execution_identity MyClinic.ExecutionIdentity
        digest_key MyClinic.InvocationDigestKey
        authority MyClinic.ApprovalAuthority
      end
      """
    ],
    schema: [
      execution_identity: [
        type: {:behaviour, AshAgent.ExecutionIdentity},
        doc: "The module implementing `AshAgent.ExecutionIdentity` for this resource."
      ],
      digest_key: [
        type: {:behaviour, AshAgent.DigestKey},
        doc: "The module implementing `AshAgent.DigestKey` for this resource."
      ],
      authority: [
        type: {:behaviour, AshAgent.Approval.Authority},
        doc: """
        The module implementing `AshAgent.Approval.Authority` for this resource: the approval
        posture in force, the holders of the host's roles, and its platform operators.
        """
      ],
      release_manifest: [
        type: {:behaviour, AshAgent.ReleaseManifest},
        doc: """
        The module implementing `AshAgent.ReleaseManifest` for this resource. With it, a
        request records the active release and an approval binds that release's digest, so
        an approval does not survive a change of release. Without it, nothing is bound.
        """
      ],
      run: [
        type: :atom,
        doc: """
        The host's resource that includes `AshAgent.Run`. With it, a run's tool call takes
        the run's `mode`, and a call of a run that is not live is answered from the run's
        `fixtures` rather than run. Without it, every row is live.
        """
      ],
      footprint_machinery: [
        type: {:list, :atom},
        default: [],
        doc: """
        Resources the host's own machinery writes through Ash during any action (its audit log, its lineage
        store). A write to one is never reported as outside a target's write footprint
        (`AshAgent.Effects.Footprint`).
        """
      ],
      pass_execution_context?: [
        type: :boolean,
        default: false,
        doc: """
        Whether a target is told the mode its invocation runs in, as `context.execution_context`
        (`:live`, `:eval` or `:shadow`). A target that reaches a provider only when it is told the
        call is live (an `ash_operations` operation) refuses every call without it, so by default no
        governed call reaches such a provider. Set it to true to let live invocations reach out.
        """
      ],
      max_attempts: [
        type: :pos_integer,
        default: 3,
        doc: """
        How many times a row is claimed before a transient failure is final. Between attempts it waits
        `AshAgent.Invocation.Failure.backoff/1`. A row that failed transiently can be made ready again with `retry`.
        """
      ]
    ]
  }

  @moduledoc """
  The `invocation` section a host fills on a resource that includes the
  `AshAgent.Invocation` fragment. The fragment brings this extension with it.

  `execution_identity`, `digest_key` and `authority` are required, and checked when the
  resource compiles. A resource that also uses `AshOban` must declare a trigger named `:execute`
  running the `:execute` action, because `request` and `apply_decision` enqueue it for
  every row they make ready, and a trigger named `:reconcile` running the `:reconcile`
  action, because nothing else settles a row whose lease expired or whose outcome is
  unknown; see `usage-rules/triggers.md`.

  #{Spark.Dsl.Extension.doc_index([@section])}

  #{Spark.Dsl.Extension.doc([@section])}
  """

  use Spark.Dsl.Extension,
    sections: [@section],
    verifiers: [AshAgent.Invocation.Verifiers.VerifyHost]
end
