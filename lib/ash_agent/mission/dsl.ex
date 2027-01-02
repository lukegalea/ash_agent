# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Dsl do
  @section %Spark.Dsl.Section{
    name: :mission,
    # Listing a done-condition must not make the mission resource need it to compile: the
    # listed module may itself need the resource. The verifier looks at it afterwards.
    no_depend_modules: [:done_conditions],
    describe: """
    What the host supplies to the `AshAgent.Mission` fragment: the `AshAgent.ExecutionIdentity`
    implementation that says whether the actor approving a mission is a person.
    """,
    examples: [
      """
      mission do
        execution_identity MyClinic.ExecutionIdentity
      end
      """
    ],
    schema: [
      execution_identity: [
        type: {:behaviour, AshAgent.ExecutionIdentity},
        doc: """
        The module implementing `AshAgent.ExecutionIdentity` for the host. `approve` asks its
        `principal_for/2` who the actor is, and only a person acting as themselves may approve.
        """
      ],
      path_enforcer: [
        type: :atom,
        doc: """
        The host's module that holds a run's tools to the `"paths"` of its mission's write
        scope. The package cannot see what path a tool touches and never calls it: naming it
        is the host's word that something does. Without one, a mission with paths is refused
        (`AshAgent.Mission.Scope`).
        """
      ],
      pins: [
        type: {:behaviour, AshAgent.Mission.Pins},
        doc: """
        The module implementing `AshAgent.Mission.Pins`: it says which code revision, policy version
        and evaluator suite version are current. `approve` records them and the approval binds them.
        Without one, a mission records none and nothing is compared.
        """
      ],
      done_conditions: [
        type: {:list, {:behaviour, AshAgent.Mission.DoneCondition}},
        default: [],
        doc: """
        The done-conditions a mission may name as its own in `done_condition`. A name outside the
        list is refused, and with no list a mission names none: its runs are decided by the run
        resource's done-condition (`AshAgent.Mission.NamedCondition`). Each must implement
        `AshAgent.Mission.DoneCondition`: a module that does not gives a compiler warning when
        this resource is compiled, and a mission that names it is refused.
        """
      ]
    ]
  }

  @moduledoc """
  The `mission` section a host fills on a resource that includes the `AshAgent.Mission`
  fragment. The fragment brings this extension with it. `execution_identity` is required,
  and checked when the resource compiles.

  #{Spark.Dsl.Extension.doc_index([@section])}

  #{Spark.Dsl.Extension.doc([@section])}
  """

  use Spark.Dsl.Extension,
    sections: [@section],
    verifiers: [AshAgent.Mission.Verifiers.VerifyHost]
end
