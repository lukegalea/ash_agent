# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Lineage do
  @moduledoc """
  Which agent run wrote a value: the run, its step, the tool call and the
  invocation, read from the context an action runs under.

  An action that an agent run calls sees `context.ash_agent`:

    * through an invocation (`AshAgent.Invocation`), the invocation's id and its key
      `run:<run id>:<step seq>:<tool call id>` (`AshAgent.Run.Stepper.invocation_key/3`);
    * as a governed read the run makes directly, the run's id only.

  A host that records something an agent produced (a finding, a judgment, a
  verification) stamps it with `from_context/1` so the record can be traced back
  to the run:

      def run(input, _opts, _context) do
        lineage = AshAgent.Lineage.from_context(input.context)
        # => %{run_id: "…", step_id: "3", tool_call_id: "call_1", invocation_id: "…"}
        ...
      end

  It returns `nil` when the action was not called by an agent run. Ids are kept as
  the strings the key carries.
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
  @spec from_context(map() | nil) :: t() | nil
  def from_context(%{ash_agent: %{} = ash_agent}), do: from_context(ash_agent)

  def from_context(%{invocation_id: id, invocation_key: key}) when is_binary(key) do
    case parse_invocation_key(key) do
      {:ok, parts} -> Map.put(parts, :invocation_id, id)
      :error -> %{invocation_id: id}
    end
  end

  def from_context(%{invocation_id: id}) when not is_nil(id), do: %{invocation_id: id}
  def from_context(%{run_id: id}) when not is_nil(id), do: %{run_id: to_string(id)}
  def from_context(_none), do: nil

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
