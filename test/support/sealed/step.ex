# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Sealed.Step do
  @moduledoc "The journal of `AshAgent.Test.Sealed.Run`, its `parts` encrypted."

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshCloak],
    fragments: [AshAgent.Step]

  postgres do
    table "sealed_steps"
    repo AshAgent.Test.Repo
  end

  cloak do
    vault({AshAgent.Test.Sealed.Vault, :resolve, []})
    attributes([:parts])
    encrypt_nil?(false)
  end

  changes do
    change {AshAgent.Test.Sealed.SealArguments, fields: [:parts]}, on: [:create]
  end
end
