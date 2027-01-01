# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Park do
  @moduledoc """
  Why a host parks a run for a person, as data: the third element of the
  `{:park, blocked_on, reason}` that `c:AshAgent.Runtime.prepare_messages/2` may answer, in
  place of a string (`AshAgent.Run`, "A parked run").

      {:park, :needs_person,
       %AshAgent.Run.Park{
         kind: :environment_broken,
         detail: "The licence lookup refuses every call.",
         evidence: ["tool_call:abc123"]
       }}

  | Field | Content |
  |---|---|
  | `kind` | what sort of help it needs, one of `kinds/0`. Required |
  | `detail` | what is wrong, for a person to read. Required, not blank; what is past 2,000 characters is cut, on a word boundary |
  | `evidence` | references to what it rests on (a tool call, a file), at most 20 of at most 500 characters |

  The run keeps them in `park_kind`, `blocked_reason` and `park_evidence` until the park is
  lifted.

  | Kind | Says |
  |---|---|
  | `:environment_broken` | what the run works in does not work: a dependency, a service |
  | `:capability_missing` | it needs a tool or an access it was not given |
  | `:test_looks_wrong` | a check it is held to seems to be wrong |
  | `:scope_must_change` | the work does not fit the scope it was approved for |
  | `:other` | none of these |

  ## It is a claim, not a decision

  A host may build one from what a model said, so read it as untrusted text. It is bounded in
  size, and the package shows it to nobody but whoever reads the run: it is never put in the
  run's conversation. A `kind` is a label a person acts on. `:scope_must_change` changes no
  scope and `:test_looks_wrong` changes no verdict, and no kind resumes a run: each of those is
  a person's act, through its own action.

  A step checks the payload it is given (`new/1`), and one that does not fit fails the run as
  `"prepare_messages_invalid"`. A host that builds one from words it did not write calls `new/1`
  first, and says what is wrong to whoever wrote them.
  """

  use Ash.TypedStruct

  @kinds [
    :environment_broken,
    :capability_missing,
    :test_looks_wrong,
    :scope_must_change,
    :other
  ]

  @max_detail 2_000
  # The most a cut gives up to end on a whole word.
  @max_word 200

  typed_struct do
    field :kind, :atom, allow_nil?: false, constraints: [one_of: @kinds]
    field :detail, :string, allow_nil?: false

    field :evidence, {:array, :string},
      allow_nil?: false,
      default: [],
      constraints: [max_length: 20, items: [max_length: 500]]
  end

  @typedoc "A payload: see the moduledoc. Only `new/1`'s is checked."
  @type t :: %__MODULE__{kind: atom(), detail: String.t(), evidence: [String.t()]}

  @doc "What a payload's `kind` may be."
  @spec kinds() :: [atom()]
  def kinds, do: @kinds

  @doc """
  A checked payload from a map, a keyword list or an `AshAgent.Run.Park`: `{:ok, park}`, or
  `{:error, error}` naming what does not fit. A `detail` that is too long is cut, not refused;
  too much `evidence` is refused, since a reference cut short points nowhere.
  """
  @spec new(t() | map() | keyword()) :: {:ok, t()} | {:error, term()}
  def new(%__MODULE__{} = park), do: park |> Map.from_struct() |> new()

  def new(params) do
    params
    |> Map.new(fn {key, value} -> {key, storable(value)} end)
    |> super()
    |> case do
      {:ok, park} -> {:ok, %{park | detail: clip(park.detail)}}
      {:error, error} -> {:error, error}
    end
  end

  @doc false
  # The text of a park as its run's `blocked_reason` holds it. Counted in codepoints, the
  # larger of the two ways a host may have Ash count (`:default_string_length_count`), and
  # cut after a whole word when one ends near enough to the limit.
  @spec clip(String.t()) :: String.t()
  def clip(text) do
    case text |> String.codepoints() |> Enum.split(@max_detail) do
      {_all, []} -> text
      {kept, [next | _]} -> whole_words(Enum.join(kept), next)
    end
  end

  defp whole_words(kept, next) do
    words =
      if String.match?(next, ~r/\A\s/u),
        do: kept,
        else: String.replace(kept, ~r/(?<=\s)\S+\z/u, "")

    words = String.trim_trailing(words)

    if words != "" and length(String.codepoints(words)) >= @max_detail - @max_word,
      do: words,
      else: kept
  end

  @doc false
  # Command output need not be text a column can hold.
  @spec storable(term()) :: term()
  def storable(text) when is_binary(text),
    do: text |> String.replace_invalid() |> AshAgent.Storable.mark()

  def storable(list) when is_list(list), do: Enum.map(list, &storable/1)
  def storable(other), do: other
end
