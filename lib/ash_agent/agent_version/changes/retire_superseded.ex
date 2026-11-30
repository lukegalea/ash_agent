# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.AgentVersion.Changes.RetireSuperseded do
  @moduledoc """
  For a host to add to `apply_publish` (see "Retiring superseded versions" in
  `AshAgent.AgentVersion`); the fragment does not. On `apply_publish`: retires the key's published versions numbered below the one being
  published, in the same tenant and the same transaction, through the resource's own
  `retire` action. A key therefore has at most one published version once its latest is
  published, and the versions it replaced start no new run.

  Runs pinned to a retired version carry on (`AshAgent.AgentVersion.Definition.check_pinned/1`
  accepts a retired version). A published version numbered above this one is left as it
  is.

  The retirements are part of the publish, which has already been authorized, so they
  run without authorization as the publishing actor; the host's audit, if it has one,
  records them as that actor's.
  """

  use Ash.Resource.Change

  require Ash.Query

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.after_action(changeset, fn changeset, published ->
      opts =
        context
        |> Ash.Context.to_opts()
        |> Keyword.merge(tenant: changeset.tenant, authorize?: false)

      changeset.resource
      |> Ash.Query.filter(
        key == ^published.key and status == :published and version < ^published.version
      )
      |> Ash.read!(opts)
      |> Enum.each(&Ash.update!(&1, %{}, Keyword.put(opts, :action, :retire)))

      {:ok, published}
    end)
  end
end
