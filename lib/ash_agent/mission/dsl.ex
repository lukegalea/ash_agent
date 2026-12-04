# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Mission.Dsl do
  @section %Spark.Dsl.Section{
    name: :mission,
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
