# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Delegation.Verifier do
  @moduledoc """
  Checks that a resource including `AshAgent.Delegation` declares the effects of `delegate`
  (`AshAgent.Effects`) as what it is:

    * `open_world?: false`: a child, its grant and the invocation's dispatch are written in
      one transaction only for a target that stays inside;
    * not `read_only?`: it is never answered inside the tool loop.

  Whether it needs an approval (`approval`) is the host's to say there.
  """

  use Spark.Dsl.Verifier

  alias AshAgent.Effects.Info
  alias Spark.Dsl.Verifier
  alias Spark.Error.DslError

  @impl true
  def verify(dsl) do
    cond do
      is_nil(Info.effect(dsl, :delegate)) ->
        error(
          dsl,
          [:effects, :delegate],
          "a run resource that delegates must declare the effects of its delegate action: " <>
            "`effects do action :delegate, kind: :execute, destructive?: false, " <>
            "open_world?: false, intent: :execute end` (extension AshAgent.Effects)"
        )

      Info.effect(dsl, :delegate).open_world? != false ->
        error(
          dsl,
          [:effects, :delegate],
          "delegate writes only to this application: declare it `open_world?: false`"
        )

      Info.effect(dsl, :delegate).read_only? == true ->
        error(
          dsl,
          [:effects, :delegate],
          "delegate starts a run: it cannot be declared `read_only?: true`"
        )

      true ->
        :ok
    end
  end

  defp error(dsl, path, message),
    do:
      {:error,
       DslError.exception(
         module: Verifier.get_persisted(dsl, :module),
         path: path,
         message: message
       )}
end
