# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Register do
  @moduledoc """
  A licensing register whose calls leave the application only when they are told they are
  live, as an `ash_operations` operation does: a call whose action context names no
  `execution_context` is refused, never assumed live. What reaches it is posted to
  `AshAgent.Test.Board`.
  """

  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    extensions: [AshAgent.Effects]

  alias AshAgent.Test.Board

  effects do
    action :enrol,
      kind: :execute,
      destructive?: false,
      idempotent?: true,
      reconcile_with: :find

    action :find, kind: :fetch, destructive?: false, idempotent?: true

    action :mode, kind: :read, read_only?: true, open_world?: false
  end

  actions do
    action :enrol, :map do
      argument :licence_number, :string, allow_nil?: false

      run fn input, _context ->
        live(input, fn key -> Board.post(input.arguments.licence_number, key) end)
      end
    end

    action :find, :map do
      argument :invocation_key, :string, allow_nil?: false

      run fn input, _context ->
        live(input, fn _key -> Board.find(input.arguments.invocation_key) end)
      end
    end

    # Reads nothing outside: it sends the process that runs it the context it was told.
    read :mode do
      prepare fn query, _context ->
        send(self(), {:told, Map.get(query.context, :execution_context, :missing)})
        Ash.DataLayer.Simple.set_data(query, [])
      end
    end
  end

  attributes do
    uuid_primary_key :id
  end

  defp live(%{context: %{execution_context: :live, ash_agent: %{invocation_key: key}}}, call),
    do: call.(key)

  defp live(_input, _call),
    do: {:error, AshAgent.BusinessError.exception(code: "execution_context_missing")}
end
