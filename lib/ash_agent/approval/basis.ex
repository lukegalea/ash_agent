# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Approval.Basis do
  @moduledoc """
  What an approval rested on, as an invocation row records it (`approval_basis`).

  | Value | Written today | Means |
  |---|---|---|
  | `:confirm`, `:four_eyes` | yes | The declaration |
  | `:small_team`, `:implementation` | yes | The posture in force (`AshAgent.Approval.Posture`) |
  | `:sole_administrator` | no, legacy | The rule a host ran before approval postures: the requester approved their own request while they were the only person who had ever held the administrator role |
  | `:unknown` | no | The row stores a word that is not in this table |

  A row says what was true when it was decided, so a retired word stays as it was
  written and is read as what it was. It is not `:small_team`, which also allows a
  self-approval where there are other administrators.

  ## Reading

  Only the words above load, whatever atoms the system happens to hold, and only as they
  are written here: `"Four_Eyes"` is another word. Any other word loads as `:unknown`: one
  such row must not make every list it is in unreadable. The word itself stays in the
  column.

  So a build older than a value reads it as `:unknown`, and treats an approval recorded
  with it as stale. Keep that in mind when you go back to an older build, or run two builds
  side by side.

  ## Writing

  Only `written/0` is accepted. Action inputs and changes refuse the legacy value and
  `:unknown`, and so does the database for an expression, in an atomic update or set on a
  create (`Ash.Changeset.atomic_set/3`). No action of the package writes them. A filter may name the legacy value, to find the rows, but not
  `:unknown`, which no column holds.

  Ash does not ask the type about an expression wrapped in `{:atomic, expression}`, on a
  create, on an update or on the update an upsert makes, and any word is stored by it. Do
  not write `approval_basis` in this way. A word stored so is read as above, and nothing is
  decided on a value of the past.

  ## Deciding

  Nothing may be decided on a value of the past (`past?/1`). A row approved on one that
  has not run yet does not run: its claim makes it `stale` with `error_code`
  `"approval_basis_retired"` (`AshAgent.Invocation.Approval.stale_reason/2`), since the
  rule it was approved under is no longer there to ask again.
  """

  @written [
    confirm: [label: "Confirmed", description: "A person confirmed it, as declared."],
    four_eyes: [
      label: "Four eyes",
      description: "Another person than the requester approved it, as declared."
    ],
    small_team: [
      label: "Small team",
      description:
        "The requester or an administrator approved it, as the small-team posture allows."
    ],
    implementation: [
      label: "Implementation",
      description: "The requester confirmed it while the organization was being set up."
    ]
  ]

  @legacy [
    sole_administrator: [
      label: "Sole administrator (retired)",
      description:
        "The requester approved it as the only person who had ever held the administrator role, " <>
          "under a rule since replaced by approval postures. Read from old rows, never written."
    ]
  ]

  @unknown [
    unknown: [
      label: "Unknown",
      description: "The row stores a word this version does not know. Never written."
    ]
  ]

  use Ash.Type.Enum, values: @written ++ @legacy ++ @unknown

  @written_values Keyword.keys(@written)
  @legacy_values Keyword.keys(@legacy)
  @past_values @legacy_values ++ Keyword.keys(@unknown)
  @listed_values @written_values ++ @legacy_values
  @stored Map.new(@listed_values, &{Atom.to_string(&1), &1})
  @refusal "must be one of %{values}"

  defoverridable cast_input: 2, cast_atomic: 2, apply_atomic_constraints: 2, generator: 1

  @doc "The values an approval decided today may record."
  @spec written() :: [AshAgent.Approval.Posture.basis()]
  def written, do: @written_values

  @doc "The values only old rows hold: read, never written."
  @spec legacy() :: [:sole_administrator]
  def legacy, do: @legacy_values

  @doc """
  Whether `basis` is a fact of the past, which nothing may be decided on: a legacy value
  or `:unknown`. False for nil, a row no approval has decided.
  """
  @spec past?(term()) :: boolean()
  def past?(basis), do: basis in @past_values

  @impl Ash.Type
  def cast_input(nil, _constraints), do: {:ok, nil}

  def cast_input(value, _constraints) do
    case match(value) do
      {:ok, basis} when basis in @written_values -> {:ok, basis}
      _past_or_unlisted -> refused()
    end
  end

  # A word outside the list is not an error: one row's would fail the read of every row.
  # The text is compared as it is: `match/1` ignores case, for people's input. Ash also
  # passes a value it has already loaded, for a calculation it works out in Elixir.
  @impl Ash.Type
  def cast_stored(nil, _constraints), do: {:ok, nil}

  def cast_stored(value, _constraints) when value in @listed_values, do: {:ok, value}
  def cast_stored(value, _constraints), do: {:ok, Map.get(@stored, value, :unknown)}

  # What a filter names: the old rows can be looked for.
  @impl Ash.Type
  def coerce(value, constraints) do
    case match(value) do
      {:ok, basis} when basis in @legacy_values -> {:ok, basis}
      _other -> cast_input(value, constraints)
    end
  end

  # Ash applies a type's constraints to an expression on an update, and not to one set on a
  # create, so the refusal goes with the cast, which it asks for on both.
  @impl Ash.Type
  def cast_atomic(value, constraints) do
    with {:atomic, cast} <- super(value, constraints),
         {:ok, checked} <- apply_atomic_constraints(cast, constraints) do
      {:atomic, checked}
    end
  end

  # An expression's value is known only to the data layer, so the refusal goes with it.
  @impl Ash.Type
  def apply_atomic_constraints(value, constraints) do
    if Ash.Expr.expr?(value) do
      {:ok,
       Ash.Expr.expr(
         if is_nil(^value) or ^value in ^@written_values do
           ^value
         else
           error(Ash.Error.Changes.InvalidChanges,
             message: ^@refusal,
             vars: %{values: ^Enum.join(@written_values, ", ")}
           )
         end
       )}
    else
      apply_constraints(value, constraints)
    end
  end

  @impl Ash.Type
  def generator(_constraints), do: StreamData.member_of(@written_values)

  defp refused, do: {:error, message: @refusal, values: Enum.join(@written_values, ", ")}
end
