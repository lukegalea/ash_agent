# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Storable do
  @moduledoc """
  Text a journal column can hold. PostgreSQL `jsonb` (and `text`) cannot store the NUL
  character (`\\u0000`): an insert that carries one fails, and a run whose step write
  fails is failed with it. A model can produce one, for example as `\\u0000` inside a
  tool call's JSON arguments, which decodes to a real NUL.

  Where each case is handled:

    * a governed tool call whose arguments hold a NUL is refused at request time, like
      any other argument that does not fit (`AshAgent.Invocation.Changes.Request`): the
      row is `rejected` with `invalid_arguments`, stored with the NUL removed, and the
      model reads the refusal as the call's result and can send it again;
    * what is only a record — a journaled message, a tool result, an invocation's
      result — is stored with the NUL removed (`strip/1`). Nothing reads a NUL back out
      of these, and refusing a result the work already produced would lose it.
  """

  @nul <<0>>

  @doc "Every binary in `term` (map keys included) with its NUL characters removed."
  @spec strip(term()) :: term()
  def strip(term) when is_binary(term) do
    if String.contains?(term, @nul), do: String.replace(term, @nul, ""), else: term
  end

  def strip(%_{} = struct), do: struct

  def strip(term) when is_map(term), do: Map.new(term, fn {k, v} -> {strip(k), strip(v)} end)
  def strip(term) when is_list(term), do: Enum.map(term, &strip/1)
  def strip(term), do: term

  @doc """
  The paths in `term` whose key or value holds a NUL, as dotted strings (`"pattern"`,
  `"filters.0.name"`); `[]` when there is none.
  """
  @spec nul_paths(term()) :: [String.t()]
  def nul_paths(term), do: paths(term, [])

  defp paths(term, path) when is_binary(term),
    do: if(String.contains?(term, @nul), do: [join(path)], else: [])

  defp paths(%_{}, _path), do: []

  defp paths(term, path) when is_map(term) do
    Enum.flat_map(term, fn {k, v} ->
      key = to_string_safe(k)

      here =
        if is_binary(k) and String.contains?(k, @nul), do: [join(path ++ [strip(key)])], else: []

      here ++ paths(v, path ++ [strip(key)])
    end)
  end

  defp paths(term, path) when is_list(term) do
    term
    |> Enum.with_index()
    |> Enum.flat_map(fn {v, i} -> paths(v, path ++ [Integer.to_string(i)]) end)
  end

  defp paths(_term, _path), do: []

  defp join([]), do: "args"
  defp join(path), do: Enum.join(path, ".")

  defp to_string_safe(k) when is_binary(k), do: k
  defp to_string_safe(k) when is_atom(k), do: Atom.to_string(k)
  defp to_string_safe(k), do: inspect(k)
end
