# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Provide.Clock do
  @moduledoc """
  The clock provider behaviour for `needs: [:clock]` (ADR 0101): an action that
  reads time runs against whatever clock is in scope
  (`AshAgent.Provide.with(%{clock: clock}, ...)`) — `now/0` is the read point
  an action calls. With no clock in scope it answers `DateTime.utc_now/0`, so a
  live action needs no provider and no branch.

  A clock is one of:

    * a struct implementing this behaviour (`AshAgent.Provide.Clock.Fixed.at/1`);
    * a zero-arity fun returning a `DateTime`;
    * a module with a `now/0` function returning a `DateTime`.
  """

  @doc "The clock's current time. The provider is passed back to the implementation."
  @callback now(provider :: term()) :: DateTime.t()

  @doc """
  The scoped clock's time, or `DateTime.utc_now/0` when no clock is in scope:
  the read point a `needs: [:clock]` action calls.
  """
  @spec now() :: DateTime.t()
  def now do
    case AshAgent.Provide.get(:clock) do
      {:ok, %mod{} = clock} -> mod.now(clock)
      {:ok, fun} when is_function(fun, 0) -> fun.()
      {:ok, mod} when is_atom(mod) -> mod.now()
      :error -> DateTime.utc_now()
    end
  end
end

defmodule AshAgent.Provide.Clock.Fixed do
  @moduledoc """
  A clock frozen at an instant: `Fixed.at(~U[2026-01-01 00:00:00Z])` answers
  `now/0` with that instant, every time — the deterministic `as_of` a
  not-live run's reads are answered from.
  """

  @behaviour AshAgent.Provide.Clock

  @enforce_keys [:at]
  defstruct [:at]

  @type t :: %__MODULE__{at: DateTime.t()}

  @doc "A clock frozen at `at` (a `DateTime`)."
  @spec at(DateTime.t()) :: t()
  def at(%DateTime{} = at), do: %__MODULE__{at: at}

  @impl true
  def now(%__MODULE__{at: at}), do: at
end
