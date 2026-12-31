# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Provide do
  @moduledoc """
  A scoped provider map for an action's declared `needs` (ADR 0101): substitutes
  the outside world for the run of the calling process.

  `with/3` scopes a map of `need => provider` to the calling process for the
  duration of `fun`: merged per key over any outer scope, recorded beside the
  execution context it runs under, and restored on exit. Outside `:live`, an
  invocation whose target declares a need with no provider refuses — recorded
  `failed` / `:denied` / `"not_provided"` on the executor's `simulate` path, the
  way a context refusal is recorded — instead of touching the real resource; in
  `:live`, providers are not consulted — a scope never widens liveness.

  The map is process-dictionary scoped on purpose: a spawned process inherits
  neither the providers nor their context, which is the rule ADR 0080 already
  states for execution contexts (an Oban job sees neither).

  ```

  AshAgent.Provide.with(%{clock: %MyClock{}, http: %MyTransport{}}, fn ->
    My.Run.start(input)
  end)

  ```
  """

  @typedoc "A provider for one declared need: any term the host reads back."
  @type provider :: term()

  @providers_key :__ash_agent_provide__
  @context_key :__ash_agent_provide_context__

  @context_opts [:eval, :scenario]

  @doc """
  Runs `fun` with `providers` in scope.

  `providers` maps a need atom to its provider; per key it merges over any
  outer scope (an inner `with` overrides only the keys it names). `opts` may
  set `context: :eval` (the default) or `:scenario` — recorded beside the
  providers, never `:live`: a scope never widens liveness. Returns `fun`'s
  result; the outer scope is restored on exit, raise or not.
  """
  @spec with(%{optional(atom()) => provider()}, keyword(), (-> result)) :: result
        when result: var
  def with(providers, opts \\ [], fun) when is_map(providers) and is_function(fun, 0) do
    context = Keyword.get(opts, :context, :eval)

    unless context in @context_opts do
      raise ArgumentError,
            "context must be :eval or :scenario, got: #{inspect(context)} — a scope never widens liveness"
    end

    outer_existed? = Process.get(@providers_key) != nil
    outer = if outer_existed?, do: Process.get(@providers_key), else: %{}
    merged = Map.merge(outer, providers)
    outer_context = Process.get(@context_key)

    Process.put(@providers_key, merged)
    Process.put(@context_key, context)

    try do
      fun.()
    after
      if outer_existed?,
        do: Process.put(@providers_key, outer),
        else: Process.delete(@providers_key)

      if outer_context,
        do: Process.put(@context_key, outer_context),
        else: Process.delete(@context_key)
    end
  end

  @doc """
  The provider in scope for `need`, or `:error` when none is: `{:ok, provider}`
  for a scoped need, `:error` otherwise (no scope, or the scope does not name
  this need).
  """
  @spec get(atom()) :: {:ok, provider()} | :error
  def get(need) when is_atom(need) do
    case Process.get(@providers_key, %{}) do
      %{^need => provider} -> {:ok, provider}
      _ -> :error
    end
  end

  @doc "Whether any provider scope is active in this process."
  @spec active?() :: boolean()
  def active?, do: Process.get(@providers_key) != nil

  @doc """
  The context the active scope runs under: `:eval` (the default) or
  `:scenario` (by explicit option). `nil` when no scope is active.
  """
  @spec context() :: :eval | :scenario | nil
  def context, do: Process.get(@context_key)

  @doc """
  The provide seam's refusal for an invocation's declared `needs`: `:ok` when
  every entry is provided in this process, or
  `{:ok, %{need: atom, target: String.t()}}` — the refusal as the executor's
  `simulate` path records it (`failed` / `:denied` / `"not_provided"`, the way a
  context refusal is recorded). `:live` callers never reach here: providers are
  consulted only outside `:live`.
  """
  @spec check_needs([String.t()] | nil | term(), Ash.Resource.record() | String.t() | nil) ::
          :ok | {:ok, %{need: atom(), target: String.t() | nil}}
  def check_needs(needs, target) when is_list(needs) do
    unmet =
      needs
      |> Enum.map(&String.to_existing_atom/1)
      |> Enum.find(&match?(:error, get(&1)))

    if unmet do
      {:ok, %{need: unmet, target: to_string(target)}}
    else
      :ok
    end
  end

  def check_needs(_needs, _target), do: :ok
end
