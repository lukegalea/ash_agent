# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Program.Feel do
  @moduledoc """
  The glue language of a tool program: FEEL, through `Boxic.FEEL`.

  FEEL is pure and total. It has no I/O, so a program's bindings, filters,
  projections and reductions need no sandbox. It has list filters
  (`visits[status = "open"]`), `for` comprehensions, `some`/`every`, contexts, and
  string and date functions, and DMN decision tables already speak it.

  A program's expressions are parsed once, when the spec is validated
  (`parse/1`), and their free names are read from the syntax tree (`refs/1`),
  so the compiler knows which earlier steps each step depends on.

  ## Values

  FEEL numbers are decimals. `to_feel/1` turns the Elixir values a host returns
  (integers, floats, atom-keyed maps) into FEEL values, and `from_feel/1` turns a
  result back: an integral decimal becomes an integer, any other decimal a float,
  and maps keep string keys.
  """

  alias Boxic.FEEL

  defmodule Expr do
    @moduledoc "A parsed FEEL expression: its source, syntax tree and free names."
    @enforce_keys [:source, :ast]
    defstruct [:source, :ast, refs: MapSet.new(), lenient_refs: MapSet.new()]

    @type t :: %__MODULE__{
            source: String.t(),
            ast: term(),
            refs: MapSet.t(String.t()),
            lenient_refs: MapSet.t(String.t())
          }
  end

  @doc """
  Parses `source`. The result's `refs` are the free names the expression must find
  in scope; `lenient_refs` are names used inside a list filter, which may instead be
  fields of the filtered item, so an unknown one there is not an error.
  """
  @spec parse(String.t()) :: {:ok, Expr.t()} | {:error, String.t()}
  def parse(source) when is_binary(source) do
    case FEEL.parse(source) do
      {:ok, ast} ->
        {strict, lenient} = walk(ast, MapSet.new(), false, {MapSet.new(), MapSet.new()})
        {:ok, %Expr{source: source, ast: ast, refs: strict, lenient_refs: lenient}}

      {:error, error} ->
        {:error, message(error)}
    end
  end

  @doc "Every name the expression may read: its strict and its lenient references."
  @spec names(Expr.t()) :: MapSet.t(String.t())
  def names(%Expr{refs: refs, lenient_refs: lenient}), do: MapSet.union(refs, lenient)

  @doc """
  Evaluates `expr` against `context` (names to Elixir values). Returns the result as
  an Elixir value (`from_feel/1`).
  """
  @spec evaluate(Expr.t(), map()) :: {:ok, term()} | {:error, String.t()}
  def evaluate(%Expr{ast: ast, source: source}, context) when is_map(context) do
    feel_context = Map.new(context, fn {name, value} -> {to_string(name), to_feel(value)} end)

    case FEEL.evaluate_ast(ast, feel_context) do
      {:ok, value} -> {:ok, from_feel(value)}
      {:error, error} -> {:error, "#{message(error)} (in `#{source}`)"}
    end
  rescue
    exception -> {:error, "#{Exception.message(exception)} (in `#{source}`)"}
  end

  @doc "An Elixir value as FEEL takes it."
  @spec to_feel(term()) :: term()
  def to_feel(value) when is_integer(value), do: Decimal.new(value)
  def to_feel(value) when is_float(value), do: Decimal.from_float(value)
  def to_feel(value) when is_boolean(value) or is_nil(value), do: value
  def to_feel(value) when is_atom(value), do: Atom.to_string(value)
  def to_feel(value) when is_list(value), do: Enum.map(value, &to_feel/1)
  def to_feel(%Decimal{} = value), do: value

  def to_feel(%module{} = value) when module in [Date, Time, NaiveDateTime, DateTime], do: value
  def to_feel(%_{} = struct), do: struct |> Map.from_struct() |> to_feel()

  def to_feel(value) when is_map(value),
    do: Map.new(value, fn {key, item} -> {to_string(key), to_feel(item)} end)

  def to_feel(value), do: value

  @doc "A FEEL value as plain Elixir data (integers, floats, string-keyed maps, lists)."
  @spec from_feel(term()) :: term()
  def from_feel(%Decimal{} = value) do
    if Decimal.integer?(value), do: Decimal.to_integer(value), else: Decimal.to_float(value)
  end

  def from_feel(value) when is_list(value), do: Enum.map(value, &from_feel/1)
  def from_feel(%_{} = struct), do: struct

  def from_feel(value) when is_map(value),
    do: Map.new(value, fn {key, item} -> {to_string(key), from_feel(item)} end)

  def from_feel(value), do: value

  defp message(%{message: message}) when is_binary(message), do: message
  defp message(other), do: inspect(other)

  # Free names of a FEEL syntax tree. `bound` holds names a surrounding
  # construct binds (for, some/every, function parameters, earlier context
  # entries, `item` inside a filter). Inside a filter predicate every unbound
  # name goes to the lenient set: it may be a field of the item.
  defp walk({:identifier, name}, bound, lenient?, {strict, lenient} = acc) do
    cond do
      MapSet.member?(bound, name) -> acc
      lenient? -> {strict, MapSet.put(lenient, name)}
      true -> {MapSet.put(strict, name), lenient}
    end
  end

  defp walk({:literal, _}, _bound, _lenient?, acc), do: acc
  defp walk({:path, base, _field}, bound, lenient?, acc), do: walk(base, bound, lenient?, acc)

  defp walk({:filter, list, predicate}, bound, lenient?, acc) do
    acc = walk(list, bound, lenient?, acc)
    walk(predicate, MapSet.put(bound, "item"), true, acc)
  end

  defp walk({:for, name, iteration, body}, bound, lenient?, acc) when is_binary(name) do
    acc = walk(iteration, bound, lenient?, acc)
    walk(body, MapSet.put(bound, name), lenient?, acc)
  end

  defp walk({:for, bindings, body}, bound, lenient?, acc) when is_list(bindings) do
    {bound, acc} =
      Enum.reduce(bindings, {bound, acc}, fn {name, iteration}, {bound, acc} ->
        {MapSet.put(bound, name), walk(iteration, bound, lenient?, acc)}
      end)

    walk(body, bound, lenient?, acc)
  end

  defp walk({:quantifier, _kind, name, list, condition}, bound, lenient?, acc) do
    acc = walk(list, bound, lenient?, acc)
    walk(condition, MapSet.put(bound, name), lenient?, acc)
  end

  defp walk({:function, params, body}, bound, lenient?, acc),
    do: walk(body, MapSet.union(bound, MapSet.new(params)), lenient?, acc)

  defp walk({:context, entries}, bound, lenient?, acc) do
    {_bound, acc} =
      Enum.reduce(entries, {bound, acc}, fn {key, value}, {bound, acc} ->
        {MapSet.put(bound, key), walk(value, bound, lenient?, acc)}
      end)

    acc
  end

  # A call's callee is a function name (a builtin such as `count`), not a value.
  defp walk({:call, {:identifier, _name}, args}, bound, lenient?, acc),
    do: walk(args, bound, lenient?, acc)

  defp walk(list, bound, lenient?, acc) when is_list(list),
    do: Enum.reduce(list, acc, &walk(&1, bound, lenient?, &2))

  defp walk(node, bound, lenient?, acc) when is_tuple(node) do
    node
    |> Tuple.to_list()
    |> Enum.drop(1)
    |> Enum.reduce(acc, fn
      child, acc when is_tuple(child) or is_list(child) -> walk(child, bound, lenient?, acc)
      _other, acc -> acc
    end)
  end

  defp walk(_other, _bound, _lenient?, acc), do: acc
end
