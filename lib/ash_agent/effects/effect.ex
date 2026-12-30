# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Effects.Effect do
  @moduledoc """
  One action's effects declaration: the `action` entity of the `effects` section.

  The four hints are MCP's tool annotations with MCP's defaults for whatever the
  declaration leaves out: `read_only?` false, `destructive?` true, `idempotent?`
  false, `open_world?` true. `kind` is an ACP tool kind and is always stated,
  because the hints cannot express `search`, `fetch`, `move` or `think`.

  `needs` names the outside resources the action touches, from the closed set
  `AshAgent.Effects.Effect.needs/0`; `fails` names the exception modules it may raise.

  Read one with `AshAgent.Effects.Info.effect/2`.
  """

  @kinds [:read, :edit, :delete, :move, :search, :execute, :think, :fetch, :switch_mode, :other]
  @approvals [:none, :confirm, :four_eyes]
  @intents [:inspect, :propose, :approve, :test, :execute]
  @write_types [:create, :update, :destroy]
  @needs [:clock, :random, :http, :llm, :fs, :tasks]

  defstruct [
    :name,
    :kind,
    :approver_role,
    :approval_expires_in,
    :intent,
    :reconcile_with,
    :verify_with,
    edits: [],
    read_only?: false,
    destructive?: true,
    idempotent?: false,
    open_world?: true,
    approval: :none,
    posture_floor?: false,
    asks_when_tainted?: false,
    changes_access?: false,
    migration?: false,
    preconditions: [],
    needs: [],
    fails: [],
    result_checks: [],
    __identifier__: nil,
    __spark_metadata__: nil
  ]

  @type kind ::
          :read
          | :edit
          | :delete
          | :move
          | :search
          | :execute
          | :think
          | :fetch
          | :switch_mode
          | :other

  @type need :: :clock | :random | :http | :llm | :fs | :tasks
  @type t :: %__MODULE__{
          name: atom(),
          kind: kind(),
          read_only?: boolean(),
          destructive?: boolean(),
          idempotent?: boolean(),
          open_world?: boolean(),
          approval: :none | :confirm | :four_eyes,
          posture_floor?: boolean(),
          asks_when_tainted?: boolean(),
          changes_access?: boolean(),
          migration?: boolean(),
          approver_role: atom() | nil,
          approval_expires_in: keyword() | nil,
          intent: :inspect | :propose | :approve | :test | :execute | nil,
          reconcile_with: atom() | nil,
          preconditions: [atom()],
          needs: [need()],
          fails: [module()],
          result_checks: [module() | {module(), keyword()}],
          verify_with: keyword() | nil,
          edits: [{module(), [:create | :update | :destroy]}],
          __identifier__: term(),
          __spark_metadata__: Spark.Dsl.Entity.spark_meta()
        }

  @doc false
  def write_types, do: @write_types
  @doc false
  def kinds, do: @kinds
  @doc false
  def approvals, do: @approvals
  @doc false
  def intents, do: @intents
  @doc "The closed set of outside resources a declaration may name in `needs`."
  def needs, do: @needs

  @doc """
  The declaration as a map with string keys and string values, in a fixed shape:
  what a host stores as a snapshot of the declaration or feeds to a digest.
  Absent options are `nil`; `approval_expires_in` becomes a map of unit to count.
  `changes_access` and `migration` are written only when true. `edits` (each resource's name with the sorted
  action types), `result_checks` (each check's name), `verify_with` (its question, id, version, against, on_low
  and judge), and `needs` and `fails` (the world the action touches and the failures it may raise) are written
  only when declared, like `posture_floor`; the judge's options and the recorder are the host's wiring and are
  left out.
  """
  @spec to_map(t()) :: %{String.t() => term()}
  def to_map(%__MODULE__{} = effect) do
    %{
      "action" => Atom.to_string(effect.name),
      "kind" => Atom.to_string(effect.kind),
      "read_only" => effect.read_only?,
      "destructive" => effect.destructive?,
      "idempotent" => effect.idempotent?,
      "open_world" => effect.open_world?,
      "approval" => Atom.to_string(effect.approval),
      "approver_role" => atom_string(effect.approver_role),
      "approval_expires_in" => expires_in(effect.approval_expires_in),
      "intent" => atom_string(effect.intent),
      "reconcile_with" => atom_string(effect.reconcile_with),
      "preconditions" => Enum.map(effect.preconditions, &Atom.to_string/1)
    }
    |> floor(effect)
    |> flag("asks_when_tainted", effect.asks_when_tainted?)
    |> flag("changes_access", effect.changes_access?)
    |> flag("migration", effect.migration?)
    |> edits(effect)
    |> world(effect)
    |> result_checks(effect)
    |> verify_with(effect)
  end

  @doc "The approval a request of `effect` asks for `run` (nil when the request is not a run's): the declared one, or `:confirm` when the run is `tainted?` and the effect `asks_when_tainted?`."
  @spec approval(t(), term() | nil) :: :none | :confirm | :four_eyes
  def approval(%__MODULE__{asks_when_tainted?: true, approval: :none}, %{tainted?: true}),
    do: :confirm

  def approval(%__MODULE__{approval: approval}, _run), do: approval

  @doc "The declaration's verifier question with its defaults, or `nil` when it has none."
  @spec verify_with(t()) :: keyword() | nil
  def verify_with(%__MODULE__{verify_with: nil}), do: nil

  def verify_with(%__MODULE__{verify_with: verify_with}),
    do: Keyword.merge([version: 1, against: [], on_low: :record, judge_opts: []], verify_with)

  # Written only when set, so a declaration without a floor keeps the digest it had
  # before floors existed, and approvals in flight when a host upgrades still bind.
  defp floor(map, %{posture_floor?: true}), do: Map.put(map, "posture_floor", true)
  defp floor(map, _effect), do: map

  # Written only when set, for the same reason as the floor.
  defp flag(map, key, true), do: Map.put(map, key, true)
  defp flag(map, _key, false), do: map

  # The declared write footprint, only when declared, so a declaration without one keeps its
  # digest. Sorted, so the order it is written in does not change the digest.
  defp edits(map, %{edits: []}), do: map

  defp edits(map, %{edits: edits}) do
    declared =
      edits
      |> Enum.map(fn {resource, types} ->
        %{
          "resource" => inspect(resource),
          "types" => types |> Enum.uniq() |> Enum.sort() |> Enum.map(&Atom.to_string/1)
        }
      end)
      |> Enum.sort_by(& &1["resource"])

    Map.put(map, "edits", declared)
  end

  # The declared world and failure set, only when declared, so a declaration without either keeps the digest
  # it had before they existed. Sorted, so the order they are written in does not change the digest.
  defp world(map, %{needs: [], fails: []}), do: map

  defp world(map, effect) do
    map =
      if effect.needs == [],
        do: map,
        else:
          Map.put(
            map,
            "needs",
            effect.needs |> Enum.uniq() |> Enum.sort() |> Enum.map(&Atom.to_string/1)
          )

    if effect.fails == [],
      do: map,
      else:
        Map.put(
          map,
          "fails",
          effect.fails |> Enum.uniq() |> Enum.sort() |> Enum.map(&Atom.to_string/1)
        )
  end

  # Checks and a verifier question change what a model reads of the action's results, so
  # they are part of the digest; like the floor, only when declared.
  defp result_checks(map, %{result_checks: []}), do: map

  defp result_checks(map, %{result_checks: checks}),
    do: Map.put(map, "result_checks", Enum.map(checks, &check_name/1))

  defp check_name({module, []}), do: inspect(module)
  defp check_name({module, opts}), do: inspect({module, opts})
  defp check_name(module), do: inspect(module)

  defp verify_with(map, %{verify_with: nil}), do: map

  defp verify_with(map, effect) do
    declared = verify_with(effect)

    Map.put(map, "verify_with", %{
      "question" => declared[:question],
      "id" => declared[:id],
      "version" => declared[:version],
      "against" => Enum.map(declared[:against], &Atom.to_string/1),
      "on_low" => Atom.to_string(declared[:on_low]),
      "judge" => module_name(declared[:judge])
    })
  end

  defp module_name(nil), do: nil
  defp module_name(module), do: inspect(module)

  defp atom_string(nil), do: nil
  defp atom_string(atom), do: Atom.to_string(atom)

  defp expires_in(nil), do: nil
  defp expires_in(duration), do: Map.new(duration, fn {unit, n} -> {Atom.to_string(unit), n} end)
end
