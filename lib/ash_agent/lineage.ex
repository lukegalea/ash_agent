# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Lineage do
  @moduledoc """
  Which agent run wrote a value: the run, its step, the tool call and the
  invocation, read from the context an action runs under.

  An action that an agent run calls sees `context.ash_agent`:

    * through an invocation (`AshAgent.Invocation`), the invocation's id and the run, step
      seq and tool call id stored with it (a run's key is
      `run:<run id>:<step seq>:<tool call id>`, `AshAgent.Run.Stepper.invocation_key/3`);
    * as a governed read the run makes directly, the run's id only.

  A host that records something an agent produced (a finding, a judgment, a
  verification) stamps it with `from_context/1` so the record can be traced back
  to the run:

      def run(input, _opts, _context) do
        lineage = AshAgent.Lineage.from_context(input.context)
        # => %{run_id: "…", step_id: "3", tool_call_id: "call_1", invocation_id: "…"}
        ...
      end

  It returns `nil` when the action was not called by an agent run, and for a context
  that is malformed (an id that is not a string or an integer is left out, never
  guessed). An invocation is attributed to the run stored with it, not to a run its key
  names: the key is chosen by whoever requested the invocation. Only ids are returned,
  never a call's arguments or result. Ids are strings.
  """

  @type t :: %{
          optional(:run_id) => String.t(),
          optional(:step_id) => String.t(),
          optional(:tool_call_id) => String.t(),
          optional(:invocation_id) => String.t()
        }

  @doc """
  The lineage in an action's context: `context.ash_agent`, or that map itself.
  `nil` when there is none.
  """
  @spec from_context(term()) :: t() | nil
  def from_context(%{ash_agent: %{} = ash_agent}), do: from_context(ash_agent)

  def from_context(%{} = context) do
    cond do
      id = ident(Map.get(context, :invocation_id)) -> invocation(id, context)
      Map.has_key?(context, :invocation_id) -> nil
      run_id = ident(Map.get(context, :run_id)) -> %{run_id: run_id}
      true -> nil
    end
  end

  def from_context(_none), do: nil

  # An invocation names its run by the columns stored with it (`AshAgent.Invocation.Executor.context/1`
  # carries them): its key is chosen by whoever requested it, so a key that merely looks like a
  # run's is not evidence of one. The key is read only for a context that carries no run
  # columns at all, and then only as far as it parses.
  defp invocation(id, context) do
    base = %{invocation_id: id}

    cond do
      Map.has_key?(context, :run_id) ->
        case ident(context.run_id) do
          nil ->
            base

          run_id ->
            base
            |> Map.put(:run_id, run_id)
            |> put_ident(:step_id, Map.get(context, :step_seq))
            |> put_ident(:tool_call_id, Map.get(context, :tool_call_id))
        end

      is_binary(Map.get(context, :invocation_key)) ->
        case parse_invocation_key(context.invocation_key) do
          {:ok, parts} -> Map.merge(base, parts)
          :error -> base
        end

      true ->
        base
    end
  end

  defp put_ident(map, key, value) do
    case ident(value) do
      nil -> map
      id -> Map.put(map, key, id)
    end
  end

  # An id as a string: a non-empty binary, or an integer. Anything else is no id.
  defp ident(value) when is_binary(value) and value != "", do: value
  defp ident(value) when is_integer(value), do: Integer.to_string(value)
  defp ident(_other), do: nil

  @doc """
  The run, step and tool call an invocation key names, for a key of the form
  `run:<run id>:<step seq>:<tool call id>`. `:error` for any other key.

      iex> AshAgent.Lineage.parse_invocation_key("run:r1:3:call_1")
      {:ok, %{run_id: "r1", step_id: "3", tool_call_id: "call_1"}}

      iex> AshAgent.Lineage.parse_invocation_key("ext:42")
      :error
  """
  @spec parse_invocation_key(String.t()) ::
          {:ok, %{run_id: String.t(), step_id: String.t(), tool_call_id: String.t()}} | :error
  def parse_invocation_key("run:" <> rest) do
    case String.split(rest, ":", parts: 3) do
      [run_id, step, call] when run_id != "" and step != "" and call != "" ->
        {:ok, %{run_id: run_id, step_id: step, tool_call_id: call}}

      _other ->
        :error
    end
  end

  def parse_invocation_key(_key), do: :error
end
