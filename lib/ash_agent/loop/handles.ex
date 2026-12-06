# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Loop.Handles do
  @moduledoc """
  The reading half of result handles. A host caps a long tool result and tells the
  model where the whole of it is kept (a handle); two read tools then give the model
  the rest in pieces instead of running the tool again. This module is those two
  reads over the stored text. Which handle names which stored result, and that a
  handle resolves only inside its own run, stay the host's: it fetches the text and
  calls these.

    * `peek/2`: `limit` characters from `offset` (default 4000, at most 16000);
    * `grep/2`: each match of a plain, case-insensitive substring, with its character
      offset and `context` x 100 characters either side (default 2, at most 10), at
      most 60 matches shown.

  Both return plain maps with string keys, ready to hand back as a tool result.
  """

  @peek_default 4_000
  @peek_max 16_000
  @grep_max 60

  @doc """
  `limit` characters of `text` from `offset`. `args` may hold an `"offset"` and a `"limit"`.
  """
  @spec peek(String.t(), map()) :: map()
  def peek(text, args) when is_binary(text) do
    total = String.length(text)
    offset = int(args["offset"], 0) |> max(0) |> min(total)
    limit = int(args["limit"], @peek_default) |> max(1) |> min(@peek_max)
    chunk = String.slice(text, offset, limit)
    next = offset + String.length(chunk)

    %{
      "offset" => offset,
      "length" => String.length(chunk),
      "total" => total,
      "next_offset" => if(next < total, do: next, else: nil),
      "text" => chunk
    }
  end

  @doc """
  The matches of the `"pattern"` in `args` within `text`. `{:error, :bad_pattern}` for a blank one.
  """
  @spec grep(String.t(), map()) :: {:ok, map()} | {:error, :bad_pattern}
  def grep(text, args) when is_binary(text) do
    pattern = args["pattern"]

    if not is_binary(pattern) or String.trim(pattern) == "" do
      {:error, :bad_pattern}
    else
      radius = (int(args["context"], 2) |> max(0) |> min(10)) * 100
      matches = :binary.matches(String.downcase(text), String.downcase(pattern))

      shown =
        matches
        |> Enum.take(@grep_max)
        |> Enum.map(fn {byte_off, len} ->
          # Downcasing can change byte lengths outside ASCII: clamp to the text.
          byte_off = min(byte_off, byte_size(text))
          from = max(byte_off - radius, 0)
          to = min(byte_off + len + radius, byte_size(text))

          %{
            "offset" => String.length(String.replace_invalid(binary_part(text, 0, byte_off))),
            "text" => String.replace_invalid(binary_part(text, from, to - from))
          }
        end)

      {:ok,
       %{
         "matches" => length(matches),
         "shown" => shown,
         "truncated" => length(matches) > @grep_max
       }}
    end
  end

  defp int(v, _default) when is_integer(v), do: v

  defp int(v, default) when is_binary(v) do
    case Integer.parse(v) do
      {n, _} -> n
      :error -> default
    end
  end

  defp int(_v, default), do: default
end
