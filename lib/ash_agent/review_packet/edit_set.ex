# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.ReviewPacket.EditSet do
  @moduledoc """
  The pure rules of a run's edit set: what a governed run wrote, shaped for a reviewer and
  sealed in a keyed digest. The host reads the log, the records and the patches; these
  functions shape what it read.

    * **Edits** are the entries of the host's change log that carry the run's correlation id
      (`edit/1`).
    * **Records** are the touched records as the viewer reads them (`touched/2`, `fields/3`);
      they are not in the digest.
    * **Files** are the run's patch set, per changed path (`file/2`), with whether the path is
      inside the write scope (`within_scope/2`).
    * **Footprint** compares the writes with what the target declares
      (`AshAgent.Effects.Footprint`), machinery excluded. It is a flag, never a block
      (`footprint/3`).
    * **Coverage** is `:complete` only when the log was read whole, the run has run and every
      part is known; otherwise it lists why not (`reasons/6`, `coverage/1`). An edit set that
      cannot be read is never an empty one.
    * **Digest** is the keyed digest of the run's own events (their ids and row hashes, in
      sequence order) and the ordered per-file digests (`seal/4`). An incomplete set binds
      nothing, so it has no digest.
  """

  alias AshAgent.Digest
  alias AshAgent.Effects.Footprint

  @shown_records 25

  @type reason ::
          :no_correlation
          | :not_run
          | :unreadable
          | :no_events
          | :more_events
          | :unknown_resource
          | :file_edits_not_recorded
          | :files_unreadable
          | :partly_hidden
          | :no_key
          | :records_omitted

  @type t :: %{
          edits: [map()] | :unreadable,
          records: [map()],
          files: :none | :not_recorded | :unreadable | [map()],
          footprint: %{declared: map() | nil, undeclared: [map()]},
          coverage: :complete | {:incomplete, [reason()]},
          digest: String.t() | nil
        }

  @doc "How many touched records a packet shows; the rest are `records_omitted`."
  @spec shown_records() :: pos_integer()
  def shown_records, do: @shown_records

  @doc "An edit set that could not be established: incomplete for `reasons`, with no digest."
  @spec empty(map() | nil, [reason()]) :: t()
  def empty(declared, reasons) do
    %{
      edits: [],
      records: [],
      files: :none,
      footprint: %{declared: declared, undeclared: []},
      coverage: {:incomplete, reasons},
      digest: nil
    }
  end

  @doc "Coverage for a list of `reasons`: `:complete` when there are none."
  @spec coverage([reason()]) :: :complete | {:incomplete, [reason()]}
  def coverage([]), do: :complete
  def coverage(reasons), do: {:incomplete, reasons}

  @doc """
  Why a set read from `events` (the log entries the viewer read), `writes` (`write/2`), `files`
  and the touched `records` (`touched/2`) is not whole. `more?` is a log cut short;
  `partly_hidden?` is a viewer who reads fewer events than exist.
  """
  @spec reasons([map()], boolean(), [map()], term(), %{omitted?: boolean()}, boolean()) ::
          [reason()]
  def reasons(events, more?, writes, files, records, partly_hidden?) do
    Enum.reject(
      [
        events == [] && :no_events,
        more? && :more_events,
        Enum.any?(writes, &is_binary(&1.resource)) && :unknown_resource,
        files == :not_recorded && :file_edits_not_recorded,
        files == :unreadable && :files_unreadable,
        partly_hidden? && :partly_hidden,
        records.omitted? && :records_omitted
      ],
      &(&1 == false)
    )
  end

  @doc "A log entry as the packet shows an edit."
  @spec edit(map()) :: map()
  def edit(event) do
    %{
      sequence: event.sequence,
      op: event.action_type,
      resource: event.resource,
      record_id: event.record_id,
      act: event.act,
      by: event.by,
      change: event.change
    }
  end

  @doc """
  A log entry as a write for the footprint check: its resource as a module when it names a
  loaded resource (`module/1`), else as the name it carries.
  """
  @spec write(map()) :: %{resource: module() | String.t(), action: term(), type: term()}
  def write(event) do
    %{
      resource: module(event.resource) || to_string(event.resource),
      action: event.action,
      type: event.action_type
    }
  end

  @doc """
  The resource a log entry names, only if it is a loaded Ash resource: a name that is not an
  existing atom is not one.
  """
  @spec module(term()) :: module() | nil
  def module(type) do
    module = type |> to_string() |> String.to_existing_atom()
    if Ash.Resource.Info.resource?(module), do: module
  rescue
    ArgumentError -> nil
  end

  # --- records ---------------------------------------------------------------------------

  @doc """
  The records `events` touched, each once with the type of its last event, split into the
  `shown` (the first `shown_records/0`) and whether any were left out (`omitted?`).
  """
  @spec touched([map()]) :: %{shown: [{term(), term(), term()}], omitted?: boolean()}
  def touched(events) do
    touched =
      events
      |> Enum.group_by(&{&1.resource, &1.record_id})
      |> Enum.map(fn {{resource, id}, some} -> {resource, id, List.last(some).action_type} end)

    {shown, rest} = Enum.split(touched, @shown_records)
    %{shown: shown, omitted?: rest != []}
  end

  @doc "A record in `state` (`:destroyed`, `:hidden`, `:unreadable`) with no fields shown."
  @spec record_state(term(), term(), atom()) :: map()
  def record_state(type, id, state),
    do: %{resource: to_string(type), id: id, state: state, fields: %{}}

  @doc "A record the viewer reads: its `fields`."
  @spec record_present(term(), term(), map()) :: map()
  def record_present(type, id, fields),
    do: %{resource: to_string(type), id: id, state: :present, fields: fields}

  @doc """
  The record's public attributes the reader may see and that are not sensitive.
  `sensitive?` is called with the resource and the attribute name.
  """
  @spec fields(Ash.Resource.t(), map(), (Ash.Resource.t(), atom() -> boolean())) :: map()
  def fields(resource, record, sensitive?) do
    for %{name: name, public?: true} <- Ash.Resource.Info.attributes(resource),
        not sensitive?.(resource, name),
        value = Map.get(record, name),
        not match?(%Ash.ForbiddenField{}, value),
        not match?(%Ash.NotLoaded{}, value),
        into: %{},
        do: {name, value}
  end

  # --- footprint -------------------------------------------------------------------------

  @doc "What the target declares it writes, or `nil` when it did not resolve."
  @spec declared({:ok, %{resource: module(), action: map()}} | term()) :: map() | nil
  def declared({:ok, %{resource: resource, action: action}}),
    do: Footprint.derive(resource, action.name)

  def declared(_unresolved), do: nil

  @doc """
  The declared footprint and the writes outside it. `machinery` are the resources whose writes
  are the host's own bookkeeping and never flagged. With a target that did not resolve, every
  write is undeclared.
  """
  @spec footprint(term(), [map()], [module()]) :: %{declared: map() | nil, undeclared: [map()]}
  def footprint(target, writes, machinery) do
    undeclared =
      case target do
        {:ok, %{resource: resource, action: action}} ->
          resource
          |> Footprint.derive(action.name)
          |> Footprint.undeclared(Enum.filter(writes, &is_atom(&1.resource)), machinery)

        _unresolved ->
          writes
      end

    %{declared: declared(target), undeclared: Enum.map(undeclared, &flag/1)}
  end

  defp flag(%{resource: resource, type: type} = write),
    do: %{resource: to_string(resource), type: type, action: write[:action]}

  # --- files -----------------------------------------------------------------------------

  @doc "A recorded patch as the packet shows a file, with where it stands against `scope_paths`."
  @spec file(map(), [String.t()] | nil) :: map()
  def file(patch, scope_paths) do
    %{
      seq: patch.seq,
      path: patch.path,
      from_path: patch.from_path,
      change: patch.change,
      additions: patch.additions,
      deletions: patch.deletions,
      digest: patch.patch_digest,
      too_large: patch.too_large,
      within_scope: within_scope([patch.path, patch.from_path], scope_paths)
    }
  end

  @doc """
  Whether `path` is inside the write scope `paths`: an entry is a path, a directory with a
  trailing slash, or a directory with a trailing `/**`. `:unknown` with no scope to compare
  with. A renamed file is inside only if both its old and its new path are.
  """
  @spec within_scope(String.t() | [String.t() | nil], [String.t()] | nil) ::
          :yes | :no | :unknown
  def within_scope(_paths, nil), do: :unknown

  def within_scope(touched, paths) do
    touched
    |> List.wrap()
    |> Enum.reject(&is_nil/1)
    |> Enum.all?(fn path -> Enum.any?(paths, &covers?(&1, path)) end)
    |> if(do: :yes, else: :no)
  end

  defp covers?(entry, path) do
    cond do
      entry == path ->
        true

      String.ends_with?(entry, "/**") ->
        String.starts_with?(path, String.trim_trailing(entry, "**"))

      String.ends_with?(entry, "/") ->
        String.starts_with?(path, entry)

      true ->
        false
    end
  end

  # --- digest ----------------------------------------------------------------------------

  @doc """
  The keyed digest of an edit set: `{:ok, digest}` over the run's own events (their ids and
  hashes) and the ordered per-file digests, under `key_result` (`{:ok, key}` from the host's
  digest key, `AshAgent.DigestKey`), or `{:incomplete, reasons}`. Not the record fields (those
  move on their own) and not the chain head (it moves with every other write).
  """
  @spec seal({:ok, binary()} | {:error, term()}, [map()], term(), [reason()]) ::
          {:ok, String.t()} | {:incomplete, [reason()]}
  def seal(_key_result, _events, _files, [_ | _] = reasons), do: {:incomplete, reasons}

  def seal({:ok, key}, events, files, []) do
    {:ok,
     Digest.hmac_hex(key, %{
       "events" => Enum.map(events, &[&1.id, &1.hash]),
       "files" => if(is_list(files), do: Enum.map(files, &[&1.path, &1.digest]), else: [])
     })}
  end

  def seal({:error, _no_key}, _events, _files, []), do: {:incomplete, [:no_key]}
end
