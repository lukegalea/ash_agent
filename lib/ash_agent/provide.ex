# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Provide do
  @moduledoc """
  Stand-ins for an action's declared `needs`, in scope for the calling process (ADR 0101).

  `with/3` holds a map of `need => provider` while `fun` runs, merged key by key over any
  outer scope, and restores the outer scope afterwards. Nothing is swapped in for you: an
  action uses a provider only where its code asks for one, with
  `AshAgent.Provide.Clock.now/0` for the time and `get/1` for any other need.

      clock = AshAgent.Provide.Clock.Fixed.at(~U[2026-01-01 00:00:00Z])

      AshAgent.Provide.with(%{clock: clock}, fn ->
        MyApp.Billing.overdue_invoices()
      end)

  The scope belongs to one process. A spawned process has none, and nor has an Oban job, so
  wrapping the call that starts a run provides nothing to the jobs that carry the run out.

  An invocation of a run that is not `:live` is refused when its target declares a need with
  no provider in the process that executes it: the row ends `failed` / `:denied` /
  `"not_provided"` and the target is not called.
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
