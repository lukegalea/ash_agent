# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Loop.Fold do
  @moduledoc """
  Keeps a long conversation inside the model's context window by shortening old tool
  results. Pure.

  `fold/3` does nothing until the estimated prompt passes `fold_at` of the window.
  Past it, each tool result older than the last `keep` is cut to its first `head`
  characters and a marker that says how much was left out. The cut moves in blocks of
  `block` results, so consecutive calls share the same folded prefix and a provider's
  prompt cache recovers after one miss rather than missing on every call.

  Tokens are estimated from characters (`chars_per_token`, 3.5): a guard, not a
  meter.

  ## Options

    * `:fold_at`: fraction of the window, default `0.6`;
    * `:keep`: most recent tool results never folded, default `6`, at least `1`;
    * `:block`: results folded at a time, default `8`;
    * `:head`: characters of a folded result kept, default `400`.
  """

  @chars_per_token 3.5

  @doc "Estimated tokens of `messages`."
  @spec tokens([map()]) :: float()
  def tokens(messages) do
    chars =
      Enum.reduce(messages, 0, fn m, acc ->
        calls =
          m
          |> Map.get(:tool_calls)
          |> List.wrap()
          |> Enum.map(&String.length(inspect(&1)))
          |> Enum.sum()

        acc + String.length(text(Map.get(m, :content))) + calls
      end)

    chars / @chars_per_token
  end

  @doc "`messages` with old tool results shortened once the prompt passes the threshold."
  @spec fold([map()], pos_integer(), keyword()) :: [map()]
  def fold(messages, window, opts \\ []) do
    fold_at = Keyword.get(opts, :fold_at, 0.6)
    # The latest result is never folded: the model is about to act on it.
    keep = opts |> Keyword.get(:keep, 6) |> max(1)
    block = Keyword.get(opts, :block, 8)
    head = Keyword.get(opts, :head, 400)

    if tokens(messages) < window * fold_at do
      messages
    else
      tool_idx =
        messages
        |> Enum.with_index()
        |> Enum.filter(fn {m, _} -> Map.get(m, :role) == :tool end)
        |> Enum.map(&elem(&1, 1))

      foldable = max(length(tool_idx) - keep, 0)
      cut = div(foldable, block) * block
      fold_set = tool_idx |> Enum.take(cut) |> MapSet.new()

      messages
      |> Enum.with_index()
      |> Enum.map(fn {m, i} -> if MapSet.member?(fold_set, i), do: elide(m, head), else: m end)
    end
  end

  defp elide(%{content: content} = m, head) do
    text = text(content)

    if String.length(text) <= head * 2 do
      m
    else
      stub =
        String.slice(text, 0, head) <>
          "… [#{String.length(text) - head} characters left out when the context was folded; " <>
          "call the tool again, narrower, if you still need them]"

      %{m | content: [ReqLLM.Message.ContentPart.text(stub)]}
    end
  end

  defp elide(m, _head), do: m

  defp text(content) when is_binary(content), do: content

  defp text(parts) when is_list(parts) do
    Enum.map_join(parts, fn
      %{text: t} when is_binary(t) -> t
      t when is_binary(t) -> t
      _ -> ""
    end)
  end

  defp text(_), do: ""
end
