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
      row is `rejected` with `invalid_arguments`, stored with the NUL marked, and the
      model reads the refusal as the call's result and can send it again;
    * what is only a record — a journaled message, a tool call's name or id, the run's
      answer, a tool result, an invocation's result — is stored with each NUL shown as the text `\\u0000` (`mark/1`), never
      dropped silently. Nothing reads a NUL back out of these, and refusing a result the
      work already produced would lose it;
    * what a host's own code returns to be stored as JSON, a done-condition's verdict, can
      hold any term: `data/1` makes it data a `jsonb` column takes, and `text/1` and
      `reason/1` make it text.
  """

  @nul <<0>>
  @mark "\\u0000"

  @doc """
  Every binary in `term` (map keys included) with each NUL character replaced by the
  visible text `\\u0000`, so what is stored shows that a NUL was there and where. A NUL is
  never dropped: dropped, it would make one key collide with another and the stored text
  would read as if the model had written something it did not.
  """
  @spec mark(term()) :: term()
  def mark(term) when is_binary(term) do
    if String.contains?(term, @nul), do: String.replace(term, @nul, @mark), else: term
  end

  def mark(%_{} = struct), do: struct

  def mark(term) when is_map(term), do: Map.new(term, fn {k, v} -> {mark(k), mark(v)} end)
  def mark(term) when is_list(term), do: Enum.map(term, &mark/1)
  def mark(term), do: term

  # Limits on what is stored of a term the package did not make. PostgreSQL refuses `jsonb`
  # nested about 15,000 levels deep and a number of more than 131,072 digits, and a small
  # term that shares its parts is as large as all its copies once written out.
  @max_depth 100
  @max_bytes 8_388_608
  @max_number Integer.pow(10, 1_000)

  # A value `fit/2` takes is stored inside an entry of a verdict, so it may nest less.
  @fit_from 10

  # The bytes an item of a map or list counts for, whatever it holds: what bounds the time
  # taken over many empty items.
  @item_cost 16

  @too_large "(left out: too large)"
  @too_deep "(left out: nested too deeply)"
  @long_number "(left out: a number of more than 1,000 digits)"

  # How much of a tuple, function or other term that is no JSON is looked at for its text.
  @text_depth 8
  @text_items 50
  @text_terms 500
  @inspected [Date, Time, NaiveDateTime, DateTime, Decimal]

  @doc """
  `term` as data a `jsonb` column can hold, for what a host returned and the package
  stores. Never raises.

  Maps (their keys as text), lists, numbers, booleans and nil stay as they are and an atom
  is its name. Text has each NUL marked (`mark/1`) and bytes that are not UTF-8 shown as
  U+FFFD. A struct is its JSON when it has one (a date, a time, a decimal); a struct without
  a usable JSON form is stored as its type name. Anything else, a tuple or a pid, is its
  `text/1`.

  What is nested more than 100 levels deep, a number of more than 1,000 digits and what
  comes after the first 8 MB or so (about 500,000 items) are left out, and a text in their
  place says so. The size is
  counted while the term is read, so a small term that repeats itself is not written out in
  full first.
  """
  @spec data(term()) :: term()
  def data(term) do
    {data, _left} = walk(term, 0, %{left: @max_bytes, whole?: false})
    data
  end

  @doc """
  `term` as `data/1` makes it with its size in bytes of JSON, or `:error` when it is over
  `max_bytes` or `data/1` would leave a part of it out.
  """
  @spec fit(term(), integer()) :: {:ok, term(), non_neg_integer()} | :error
  def fit(term, max_bytes) do
    {data, _state} = walk(term, @fit_from, %{left: max_bytes, whole?: true})
    size = byte_size(Jason.encode!(data))
    if size <= max_bytes, do: {:ok, data, size}, else: :error
  catch
    {__MODULE__, :left_out} -> :error
  end

  # Each step takes what it will write from `left`, never more than the JSON it makes when
  # the whole is asked for, so nothing that fits is refused.
  defp walk(term, _depth, %{left: left} = state) when left <= 0, do: over(term, state)

  defp walk(term, _depth, state) when is_binary(term) do
    if byte_size(term) > state.left do
      left_out(state)
      {cut(term, state.left), %{state | left: 0}}
    else
      {clean(term), take(state, byte_size(term) + 2)}
    end
  end

  defp walk(term, _depth, state) when is_boolean(term) or is_nil(term) or is_float(term),
    do: {term, take(state, 1)}

  defp walk(term, _depth, state) when is_integer(term) do
    if long?(term) do
      left_out(state)
      {@long_number, take(state, 1)}
    else
      {term, take(state, digits(term))}
    end
  end

  defp walk(term, depth, state) when is_atom(term),
    do: term |> Atom.to_string() |> walk(depth, state)

  defp walk(%_{} = struct, depth, state) do
    case json(struct) do
      {:ok, json} -> walk(json, depth, state)
      :error -> struct |> type() |> walk(depth, state)
    end
  end

  defp walk(term, depth, state) when (is_map(term) or is_list(term)) and depth >= @max_depth do
    left_out(state)
    {@too_deep, take(state, 1)}
  end

  defp walk(term, depth, state) when is_map(term),
    do: term |> :maps.iterator() |> :maps.next() |> pairs(depth + 1, item(state), [])

  defp walk(term, depth, state) when is_list(term) do
    if List.improper?(term),
      do: term |> text() |> walk(depth, state),
      else: items(term, depth + 1, item(state), [])
  end

  defp walk(term, depth, state), do: term |> text() |> walk(depth, state)

  defp items([], _depth, state, done), do: {Enum.reverse(done), state}

  defp items(_more, _depth, %{left: left} = state, done) when left <= 0 do
    left_out(state)
    {Enum.reverse([@too_large | done]), state}
  end

  defp items([item | more], depth, state, done) do
    {item, state} = walk(item, depth, item(state))
    items(more, depth, state, [item | done])
  end

  defp pairs(:none, _depth, state, done), do: {Map.new(done), state}

  defp pairs(_more, _depth, %{left: left} = state, done) when left <= 0 do
    left_out(state)
    {Map.new([{"…", @too_large} | done]), state}
  end

  defp pairs({key, value, more}, depth, state, done) do
    {key, state} = key |> text() |> walk(depth, state)
    {value, state} = walk(value, depth, item(state))
    more |> :maps.next() |> pairs(depth, state, [{key, value} | done])
  end

  defp over(_term, state) do
    left_out(state)
    {@too_large, state}
  end

  # Nothing may be left out of what is asked for whole.
  defp left_out(%{whole?: true}), do: throw({__MODULE__, :left_out})
  defp left_out(_state), do: :ok

  defp take(state, bytes), do: %{state | left: state.left - bytes}

  # Asked for whole, the JSON is measured at the end: what is taken here must not be over it.
  defp item(%{whole?: true} = state), do: state
  defp item(state), do: take(state, @item_cost)

  defp cut(text, bytes), do: clean(binary_part(text, 0, bytes)) <> "… " <> @too_large

  defp clean(text), do: text |> String.replace_invalid() |> mark()

  defp long?(number), do: number >= @max_number or number <= -@max_number

  # At most the digits of `number`, without writing it out.
  defp digits(number) when number in -1_000_000_000_000..1_000_000_000_000, do: 1
  defp digits(number), do: :erlang.external_size(number)

  # A struct's JSON, as data. Its fields are measured first: an encoder writes a part that
  # is shared once for each time it is met.
  defp json(struct) do
    with left when left > 0 <- measure(Map.from_struct(struct), @max_bytes),
         {:ok, json} <- Jason.encode(struct),
         {:ok, data} <- Jason.decode(json) do
      {:ok, data}
    else
      _no_json -> :error
    end
  rescue
    _no_json -> :error
  catch
    _kind, _value -> :error
  end

  defp type(%module{}), do: inspect(module)

  # What is left of `left` after everything in `term`, or 0.
  defp measure(_term, left) when left <= 0, do: 0
  defp measure(term, left) when is_binary(term), do: left - @item_cost - byte_size(term)

  defp measure(term, left) when is_integer(term),
    do: if(long?(term), do: 0, else: left - @item_cost)

  defp measure([head | tail], left), do: measure(tail, measure(head, left - @item_cost))

  defp measure(term, left) when is_map(term),
    do: term |> :maps.iterator() |> :maps.next() |> measure_pairs(left - @item_cost)

  defp measure(term, left) when is_tuple(term), do: term |> Tuple.to_list() |> measure(left)
  defp measure(_term, left), do: left - @item_cost

  defp measure_pairs(:none, left), do: left
  defp measure_pairs(_more, left) when left <= 0, do: 0

  defp measure_pairs({key, value, more}, left),
    do: more |> :maps.next() |> measure_pairs(measure(value, measure(key, left)))

  @doc """
  `term` as text a column can hold. Never raises. Text is cleaned as `data/1` cleans it, an
  atom is its name, and a number, a charlist or a struct whose JSON is text (a date) is that
  text. Anything else is its `inspect/1`, of its first parts when it is large, in which a
  struct without a usable JSON form is its type name.
  """
  @spec text(term()) :: String.t()
  def text(term) when is_binary(term), do: clean(term)
  def text(term) when is_atom(term), do: term |> Atom.to_string() |> clean()
  def text(term) when is_float(term), do: to_string(term)

  def text(term) when is_integer(term),
    do: if(long?(term), do: @long_number, else: to_string(term))

  def text(%_{} = struct) do
    case json(struct) do
      {:ok, text} when is_binary(text) -> clean(text)
      {:ok, data} -> data |> shown() |> clean()
      :error -> type(struct)
    end
  end

  def text([_ | _] = list) do
    if not List.improper?(list) and List.ascii_printable?(list),
      do: List.to_string(list),
      else: list |> shown() |> clean()
  end

  def text(term), do: term |> shown() |> clean()

  @doc """
  The reason a host returned for something that could not be done, as text. An exception is
  its message, as the host chose to return it; an atom is its `inspect/1`; anything else is
  its `text/1`.

  What was **raised** is not for this function: its message may quote what the failing code was
  reading, so name its type (`raised/1`).
  """
  @spec reason(term()) :: String.t()
  def reason(%_{__exception__: true} = error), do: error |> Exception.message() |> text()
  def reason(term) when is_atom(term), do: term |> inspect() |> clean()
  def reason(term), do: text(term)

  @doc "The type of a raised exception, and never its message."
  @spec raised(Exception.t()) :: String.t()
  def raised(error), do: type(error)

  defp shown(term) do
    {term, _left} = plain(term, 0, @text_terms)
    inspect(term, limit: @text_items)
  end

  # `term` with no struct left in it but a date, a time or a decimal, whose `inspect/1` shows
  # what its JSON does, and with what is past the limits as `:...`.
  defp plain(_term, depth, left) when left <= 0 or depth > @text_depth, do: {:..., left}

  defp plain(%_{} = struct, _depth, left) do
    case json(struct) do
      {:ok, _json} when struct.__struct__ in @inspected -> {struct, left - 1}
      {:ok, text} when is_binary(text) -> {text, left - 1}
      _no_text -> {struct.__struct__, left - 1}
    end
  end

  defp plain(term, depth, left) when is_map(term) do
    {pairs, left} =
      term
      |> Enum.take(@text_items + 1)
      |> Enum.map_reduce(left - 1, fn {key, value}, left ->
        {key, left} = plain(key, depth + 1, left)
        {value, left} = plain(value, depth + 1, left)
        {{key, value}, left}
      end)

    {Map.new(pairs), left}
  end

  defp plain(term, depth, left) when is_tuple(term) do
    {items, left} =
      term
      |> Tuple.to_list()
      |> Enum.take(@text_items + 1)
      |> Enum.map_reduce(left - 1, &plain(&1, depth + 1, &2))

    {List.to_tuple(items), left}
  end

  defp plain([_ | _] = list, depth, left), do: plain_list(list, depth + 1, left, @text_items + 1)

  defp plain(term, _depth, left) when is_integer(term),
    do: {if(long?(term), do: :..., else: term), left - 1}

  defp plain(term, _depth, left), do: {term, left - 1}

  defp plain_list([head | tail], depth, left, items) when items > 0 do
    {head, left} = plain(head, depth, left)
    {tail, left} = plain_list(tail, depth, left, items - 1)
    {[head | tail], left}
  end

  defp plain_list([], _depth, left, _items), do: {[], left}
  defp plain_list([_ | _], _depth, left, _items), do: {[], left}
  defp plain_list(tail, depth, left, _items), do: plain(tail, depth, left)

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
        if is_binary(k) and String.contains?(k, @nul), do: [join(path ++ [mark(key)])], else: []

      here ++ paths(v, path ++ [mark(key)])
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
