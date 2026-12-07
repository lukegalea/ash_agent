# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Narrowing do
  @moduledoc """
  A run that only shrinks what its pinned version may do: a per-call, ephemeral agent
  that needs no publish.

  A narrowing is given to `start` as a map, any of:

    * `"tools"`: the targets the run may offer, a subset of the version's toolset
      (`"Resource.Module.action"`, as the toolset names them). A target the version does
      not pin is refused: a narrowing never adds a tool.
    * `"write_scope"`: path globs (`*` within a segment, `**` across segments, `?` one
      character) that bound what the run's writes may touch. Recorded here and offered to
      the host through `write_allowed?/2`; enforcing it is the host's tools' job.
    * `"limits"`: any of `max_steps`, `max_tool_calls`, `deadline` (seconds) and
      `token_budget`, each at most the version's own (when the version has one). A limit
      above the version's is refused, never clamped silently.
    * `"variables"`: values for `{{name}}` variables the version's instructions declare,
      merged into the run's `variables`. Naming a variable the instructions do not declare
      is refused; giving one a different value than the run's own `variables` is refused.
    * `"decided_by"`: what chose this narrowing (a decision row, a chooser version), up to
      512 characters, recorded as given.

  Anything else is refused. The normalized narrowing and its digest
  (`AshAgent.Digest.sha256_hex/1` over it) are recorded on the run, so a narrowed run is
  as auditable as a published version: anyone holding the same narrowing recomputes the
  digest.

  Widening authority (a tool the version does not pin, a higher limit) is never a
  narrowing: it is a new draft, evaluated, and published by a person.
  """

  alias AshAgent.AgentVersion.Definition

  @keys ~w(tools write_scope limits variables decided_by)
  @limit_keys ~w(max_steps max_tool_calls deadline token_budget)

  @type t :: %{optional(String.t()) => term()}

  @doc """
  Checks `narrowing` against `version` and returns it normalized (string keys, sorted
  tools and globs), or an error naming what is wrong. `nil` and `%{}` mean no narrowing.
  """
  @spec validate(map() | nil, map(), map()) :: {:ok, t() | nil} | {:error, String.t()}
  def validate(narrowing, version, run_variables \\ %{})

  def validate(nil, _version, _run_variables), do: {:ok, nil}
  def validate(narrowing, _version, _run_variables) when narrowing == %{}, do: {:ok, nil}

  def validate(narrowing, version, run_variables) when is_map(narrowing) do
    narrowing = stringify(narrowing)

    with :ok <- known_keys(narrowing),
         {:ok, tools} <- tools(narrowing["tools"], version),
         {:ok, scope} <- write_scope(narrowing["write_scope"]),
         {:ok, limits} <- limits(narrowing["limits"], version),
         {:ok, variables} <- variables(narrowing["variables"], version, run_variables),
         {:ok, decided_by} <- decided_by(narrowing["decided_by"]) do
      {:ok,
       %{
         "tools" => tools,
         "write_scope" => scope,
         "limits" => limits,
         "variables" => variables,
         "decided_by" => decided_by
       }
       |> Enum.reject(fn {_key, value} -> is_nil(value) end)
       |> Map.new()}
    end
  end

  def validate(_other, _version, _run_variables), do: {:error, "must be a map"}

  @doc "The narrowing's digest, or nil for no narrowing."
  @spec digest(t() | nil) :: String.t() | nil
  def digest(nil), do: nil
  def digest(narrowing), do: AshAgent.Digest.sha256_hex(narrowing)

  @doc """
  The limits a run works under: the version's, each lowered to the narrowing's where the
  narrowing names one. String keys.
  """
  @spec effective_limits(map() | nil, t() | nil) :: map()
  def effective_limits(version_limits, narrowing) do
    base = stringify(version_limits || %{})

    narrowing
    |> Kernel.||(%{})
    |> Map.get("limits", %{})
    |> stringify()
    |> Enum.reduce(base, fn {key, value}, acc ->
      Map.update(acc, key, value, fn
        nil -> value
        current -> min(current, value)
      end)
    end)
  end

  @doc "Whether a step of a run narrowed by `narrowing` may offer `target`."
  @spec offers?(t() | nil, String.t()) :: boolean()
  def offers?(nil, _target), do: true

  def offers?(narrowing, target) do
    case Map.get(narrowing, "tools") do
      nil -> true
      tools -> target in tools
    end
  end

  @doc """
  Whether every path `glob` can match is also matched by one of `scope_globs`: a
  narrowed run under a mission may only shrink the mission's approved write scope.

  Conservative: a scope segment `*` covers any one segment, a trailing `**` covers
  everything after its literal prefix, and everything else must be a literal inside the
  scope (or the same segment). A glob that cannot be shown to be inside is refused
  rather than guessed at.
  """
  @spec within_scope?(String.t(), [String.t()]) :: boolean()
  def within_scope?(glob, scope_globs) when is_binary(glob) and is_list(scope_globs) do
    Enum.any?(scope_globs, &glob_covered?(glob, &1))
  end

  defp glob_covered?(_glob, "**"), do: true

  defp glob_covered?(glob, scope) do
    glob_segments = String.split(glob, "/")
    scope_segments = String.split(scope, "/")

    case Enum.find_index(scope_segments, &(&1 == "**")) do
      nil ->
        length(glob_segments) == length(scope_segments) and
          Enum.zip(glob_segments, scope_segments)
          |> Enum.all?(fn {glob, scope} -> segment_covered?(glob, scope) end)

      last when last == length(scope_segments) - 1 ->
        length(glob_segments) >= last + 1 and
          Enum.zip(Enum.take(glob_segments, last), Enum.take(scope_segments, last))
          |> Enum.all?(fn {glob, scope} -> segment_covered?(glob, scope) end)

      _middle ->
        glob == scope
    end
  end

  defp segment_covered?("**", "**"), do: true
  defp segment_covered?("**", _scope), do: false
  defp segment_covered?(_glob, "*"), do: true
  defp segment_covered?(glob, scope) when glob == scope, do: true

  defp segment_covered?(glob, scope) do
    not String.contains?(glob, ["*", "?"]) and glob_match?(scope, glob)
  end

  @doc """
  Whether a write to `path` (relative to the workspace root) is inside the narrowing's
  write scope. No narrowing, or no `write_scope`, allows every path.
  """
  @spec write_allowed?(t() | nil, String.t()) :: boolean()
  def write_allowed?(nil, _path), do: true

  def write_allowed?(narrowing, path) do
    case Map.get(narrowing, "write_scope") do
      nil -> true
      globs -> Enum.any?(globs, &glob_match?(&1, path))
    end
  end

  # --- checks --------------------------------------------------------------

  defp known_keys(narrowing) do
    case Map.keys(narrowing) -- @keys do
      [] ->
        :ok

      unknown ->
        {:error, "names what a narrowing cannot hold: #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp tools(nil, _version), do: {:ok, nil}

  defp tools(tools, version) when is_list(tools) do
    pinned =
      (version.toolset || [])
      |> Enum.map(&(&1["target"] || &1[:target]))
      |> MapSet.new()

    cond do
      not Enum.all?(tools, &is_binary/1) ->
        {:error, "tools must be target names (strings)"}

      (extra = Enum.reject(tools, &MapSet.member?(pinned, &1))) != [] ->
        {:error,
         "a narrowing only removes tools; the pinned version does not offer " <>
           Enum.join(Enum.sort(Enum.uniq(extra)), ", ")}

      true ->
        {:ok, tools |> Enum.uniq() |> Enum.sort()}
    end
  end

  defp tools(_other, _version), do: {:error, "tools must be a list of target names"}

  defp write_scope(nil), do: {:ok, nil}

  defp write_scope(globs) when is_list(globs) do
    if Enum.all?(
         globs,
         &(is_binary(&1) and &1 != "" and not String.starts_with?(&1, "/") and
             not String.contains?(&1, ".."))
       ) do
      {:ok, globs |> Enum.uniq() |> Enum.sort()}
    else
      {:error, "write_scope must be relative path globs without '..'"}
    end
  end

  defp write_scope(_other), do: {:error, "write_scope must be a list of path globs"}

  defp limits(nil, _version), do: {:ok, nil}

  defp limits(limits, version) when is_map(limits) do
    limits = stringify(limits)
    version_limits = stringify(version.limits || %{})

    Enum.reduce_while(limits, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      ceiling = version_limits[key]

      cond do
        key not in @limit_keys ->
          {:halt, {:error, "limits cannot name #{key}"}}

        not (is_integer(value) and value >= 1) ->
          {:halt, {:error, "limit #{key} must be a positive integer"}}

        is_integer(ceiling) and value > ceiling ->
          {:halt,
           {:error,
            "a narrowing only lowers limits; #{key} #{value} is above the version's #{ceiling}"}}

        true ->
          {:cont, {:ok, Map.put(acc, key, value)}}
      end
    end)
  end

  defp limits(_other, _version), do: {:error, "limits must be a map"}

  defp variables(nil, _version, _run_variables), do: {:ok, nil}

  defp variables(values, version, run_variables) when is_map(values) do
    values = stringify(values)
    declared = Definition.variables(version.instructions)
    run_variables = stringify(run_variables || %{})

    cond do
      (undeclared = Map.keys(values) -- declared) != [] ->
        {:error,
         "the version's instructions declare no #{Enum.join(Enum.sort(undeclared), ", ")}"}

      (clash =
         Enum.filter(values, fn {k, v} ->
           Map.has_key?(run_variables, k) and run_variables[k] != v
         end)) != [] ->
        {:error,
         "gives #{clash |> Enum.map(&elem(&1, 0)) |> Enum.sort() |> Enum.join(", ")} a value other than the run's"}

      true ->
        {:ok, values}
    end
  end

  defp variables(_other, _version, _run_variables), do: {:error, "variables must be a map"}

  defp decided_by(nil), do: {:ok, nil}

  defp decided_by(value) when is_binary(value) and byte_size(value) <= 512, do: {:ok, value}

  defp decided_by(_other), do: {:error, "decided_by must be a string of at most 512 bytes"}

  # --- globs ---------------------------------------------------------------

  defp glob_match?(glob, path) do
    Regex.match?(glob_regex(glob), path)
  end

  defp glob_regex(glob) do
    body =
      glob
      |> tokens()
      |> Enum.map_join(fn
        :globstar_slash -> "(?:.*/)?"
        :globstar -> ".*"
        :star -> "[^/]*"
        :any -> "[^/]"
        {:lit, char} -> Regex.escape(char)
      end)

    Regex.compile!("\\A" <> body <> "\\z")
  end

  defp tokens(""), do: []
  defp tokens("**/" <> rest), do: [:globstar_slash | tokens(rest)]
  defp tokens("**" <> rest), do: [:globstar | tokens(rest)]
  defp tokens("*" <> rest), do: [:star | tokens(rest)]
  defp tokens("?" <> rest), do: [:any | tokens(rest)]

  defp tokens(<<char::utf8, rest::binary>>), do: [{:lit, <<char::utf8>>} | tokens(rest)]

  defp stringify(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), value} end)
end
