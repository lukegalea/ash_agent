# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Run.Toolset do
  @moduledoc """
  The tools a step offers the model: its pinned version's toolset, as ash_ai builds them
  (`AshAi.Tools.build/2` over each target's action, the schema the target's digest was
  taken over).

  Each tool is one of two kinds, decided by its action, never by a hint:

    * **in-loop**: an Ash `:read` action whose effects declaration does not reach outside
      (`open_world?: false`). It runs inside the tool loop as the executing actor, under
      that actor's policies. It is offered only when the actor may run it (`Ash.can?`).
    * **governed**: anything else. The loop is never allowed to run it: the approval
      rule answers `:ask`, the loop stops, and the call becomes an invocation.

  A call naming a tool the step did not offer is refused in the loop.

  An in-loop read's result is checked against its target's effects declaration
  (`AshAgent.Run.ToolResult`) inside the callback the loop is handed, so what the loop
  journals and the model reads is the checked result.

  A target its domain (or its resource) exposes as an ash_ai `tool` is offered as that
  tool: its name, its description and the query controls it shows (`action_parameters`,
  `load`, `select`) are the ones declared there. Any other target is offered with ash_ai's
  defaults, named after its resource's last module segment and its action, in snake case:
  `CredentialCheck.record` is `credential_check_record`.
  """

  alias AshAgent.Invocation.Target
  alias AshAgent.Run.ToolResult

  defstruct tools: [], extra_tools: [], by_name: %{}

  @type tool :: %{
          name: String.t(),
          target: String.t(),
          resolved: map(),
          in_loop?: boolean(),
          callback: (map(), map() -> term()),
          inputs: MapSet.t(String.t()),
          controls: MapSet.t(String.t())
        }

  @type t :: %__MODULE__{
          tools: [ReqLLM.Tool.t()],
          extra_tools: list(),
          by_name: %{String.t() => tool()}
        }

  @doc "The tools `version` offers `actor` in `tenant`."
  @spec build(map(), term(), term()) :: t()
  def build(version, actor, tenant) do
    tools =
      for entry <- version.toolset || [],
          name = entry["target"] || entry[:target],
          {:ok, target} <- [Target.resolve(name)],
          tool = tool(name, target),
          offered?(tool, actor, tenant),
          do: tool

    %__MODULE__{
      tools: Enum.map(tools, & &1.req_llm),
      extra_tools: Enum.map(tools, &{&1.req_llm, loop_callback(&1)}),
      by_name: Map.new(tools, &{&1.name, Map.delete(&1, :req_llm)})
    }
  end

  @doc "Whether the resolved `target` is read inside the loop, rather than governed."
  @spec in_loop?(Target.t()) :: boolean()
  def in_loop?(%{action: action, effect: effect}),
    do: action.type == :read and not effect.open_world?

  @doc "`toolset` with only the tools `keep?` is true of."
  @spec filter(t(), (tool() -> boolean())) :: t()
  def filter(%__MODULE__{} = toolset, keep?) do
    by_name = Map.filter(toolset.by_name, fn {_name, tool} -> keep?.(tool) end)

    %__MODULE__{
      tools: Enum.filter(toolset.tools, &is_map_key(by_name, &1.name)),
      extra_tools: Enum.filter(toolset.extra_tools, fn {t, _} -> is_map_key(by_name, t.name) end),
      by_name: by_name
    }
  end

  @doc "The tool's name for the target `resource.action`: the declared tool's, or the default."
  @spec tool_name(Ash.Resource.t(), atom()) :: String.t()
  def tool_name(resource, action) do
    case declared(resource, action) do
      %AshAi.Tool{name: name} ->
        to_string(name)

      nil ->
        short = resource |> Module.split() |> List.last() |> Macro.underscore()
        "#{short}_#{action}"
    end
  end

  @doc "The tool named `name`, or nil."
  @spec lookup(t(), String.t()) :: tool() | nil
  def lookup(%__MODULE__{by_name: by_name}, name), do: Map.get(by_name, name)

  @doc """
  The approval rule the loop asks for every call: `:ok` for an in-loop read, `:ask` for a
  governed tool, a denial for a tool the step did not offer.
  """
  @spec approver(t()) :: (map(), map() -> :ok | :ask | {:deny, String.t()})
  def approver(toolset) do
    fn call, _context ->
      case lookup(toolset, call.name) do
        %{in_loop?: true} -> :ok
        %{in_loop?: false} -> :ask
        nil -> {:deny, "this tool is not offered"}
      end
    end
  end

  @doc """
  The arguments to request a governed call with: the action's inputs (ash_ai sends them
  under `"input"`) and, for an update or destroy, the record's primary key beside them.

  A call whose arguments cannot be read as that (`normalize/2`) is read as no arguments
  here; `request_args/2` says why instead.
  """
  @spec args(tool(), map() | String.t()) :: map()
  def args(tool, arguments) do
    case request_args(tool, arguments) do
      {:ok, args} -> args
      {:error, _messages} -> %{}
    end
  end

  @doc """
  The arguments to request a governed call with, or why the call's arguments cannot be
  read (`normalize/2`). A call the second way is answered with `refusal/1`; it is never
  requested, and it never fails the run.
  """
  @spec request_args(tool(), term()) :: {:ok, map()} | {:error, [String.t()]}
  def request_args(tool, arguments) do
    with {:ok, normalized} <- normalize(tool, arguments) do
      input = normalized["input"]

      if tool.resolved.action.type in [:update, :destroy] do
        keys = tool.resolved.resource |> Ash.Resource.Info.primary_key() |> Enum.map(&to_string/1)
        {:ok, Map.merge(input, Map.take(normalized, keys))}
      else
        {:ok, input}
      end
    end
  end

  @doc """
  A call's arguments as the tool reads them: the arguments object, with the action's
  inputs as an object under `"input"`, or the messages that say what is wrong.

    * `"input"` an object, or absent with no arguments at all: as is.
    * `"input"` null: no inputs.
    * `"input"` anything else, a string included (even one holding JSON): refused. A
      string is not decoded; the model is told to send the object itself, as ash_ai
      tells it in the loop.
    * no `"input"`, and every top-level key is one of the action's inputs or one of the
      tool's own controls (its query parameters, its primary key): the inputs are taken
      as `"input"`. A name that is both an input and a control stays a control.
    * no `"input"`, and any other top-level key: refused, saying the inputs go under
      `"input"`. The inputs are not guessed from a map that also holds keys of no meaning.
    * arguments that are not a JSON object, or text that is not valid JSON: refused.
      Nothing in this function raises.
  """
  @spec normalize(tool(), term()) :: {:ok, map()} | {:error, [String.t()]}
  def normalize(tool, arguments) do
    with {:ok, args} <- object(arguments) do
      case Map.fetch(args, "input") do
        :error -> flat(tool, args)
        {:ok, nil} -> {:ok, Map.put(args, "input", %{})}
        {:ok, input} when is_map(input) -> {:ok, args}
        {:ok, other} -> {:error, [bad_input(other)]}
      end
    end
  end

  @doc """
  What the model sent as the arguments of each call of its latest turn, by call id: the
  text itself, or `:lost` when the provider layer says it could not read that text.

  A loop hands a call over with its arguments already decoded, and the decoding is
  forgiving: it closes what a cut-off text left open, strips code fences and trailing
  commas, and reads text it cannot repair as no arguments at all. A governed call is
  requested from what the model sent, read strictly (`normalize/2`), never from that
  reading: nothing is run with arguments the model did not write. `messages` end in the
  turn whose calls are asked about (the loop's messages, or a run's journal).
  """
  @spec sent([map()]) :: %{String.t() => String.t() | nil | :lost}
  def sent(messages) do
    {_results, rest} =
      messages |> Enum.reverse() |> Enum.split_while(&(Map.get(&1, :role) == :tool))

    case rest do
      [%{role: :assistant, tool_calls: [_ | _] = calls} | _] ->
        for %ReqLLM.ToolCall{id: id, function: function} <- calls, into: %{} do
          {id,
           if(lost?(function), do: :lost, else: function[:arguments] || function["arguments"])}
        end

      _no_calls ->
        %{}
    end
  end

  # ReqLLM marks a call whose arguments it could not read (`{:args_lost, reason}`); a
  # journal keeps that mark in another shape, so it is looked for by name.
  defp lost?(function) do
    metadata = function[:metadata] || function["metadata"] || %{}

    is_map(metadata) and
      Enum.any?([:error, "error"], fn key ->
        inspect(Map.get(metadata, key)) =~ "args_lost"
      end)
  end

  @doc """
  What the model reads for a call that was refused for its arguments: the same shape as
  a request the invocation itself refused (`error`, `code`, and one entry in `errors`
  for each message), so one refusal reads the same wherever it was made.
  """
  @spec refusal([String.t()]) :: String.t()
  def refusal(messages) do
    Jason.encode!(%{
      error: "not run: rejected",
      code: "invalid_arguments",
      errors: Enum.map(messages, &%{path: "input", message: &1})
    })
  end

  @doc """
  Runs an in-loop read for `call` again, outside the loop, returning the result's text.
  `context` is the tool context the loop gives its tools (`actor`, `tenant`, `context`),
  so the read runs as it would have in the loop.
  """
  @spec run_read(tool(), map(), map()) :: String.t()
  def run_read(%{in_loop?: true} = tool, call, context) do
    case read(tool, call.arguments, context) do
      {:ok, content} -> content
      {:error, content} -> content
    end
  end

  # An in-loop read, in the loop or run again outside it: its arguments read strictly, its
  # result checked against its target's declaration (`AshAgent.Run.ToolResult`) before
  # anything returns it to be journaled.
  defp read(tool, arguments, context) do
    case normalize(tool, arguments) do
      {:ok, arguments} ->
        case tool.callback.(arguments, context) do
          {:ok, content, _raw} -> ToolResult.screen(tool, arguments["input"], content, context)
          other -> other
        end

      {:error, messages} ->
        {:error, refusal(messages)}
    end
  end

  defp tool(name, target) do
    action = target.action
    in_loop? = in_loop?(target)

    {req_llm, callback} =
      target.resource
      |> declared(action.name)
      |> Kernel.||(%AshAi.Tool{
        name: tool_name(target.resource, action.name),
        resource: target.resource,
        arguments: [],
        load: []
      })
      |> Map.merge(%{action: action, domain: Ash.Resource.Info.domain(target.resource)})
      |> AshAi.Tools.build()

    %{
      name: req_llm.name,
      target: name,
      resolved: target,
      in_loop?: in_loop?,
      callback: callback,
      inputs: inputs(target),
      controls: controls(target, req_llm),
      req_llm: req_llm
    }
  end

  # The ash_ai tool the resource's domain, or the resource itself, declares for `action`.
  defp declared(resource, action) do
    domain = Ash.Resource.Info.domain(resource)
    declared = if domain, do: AshAi.Info.tools(domain), else: []

    Enum.find(declared ++ AshAi.Info.tools(resource), fn tool ->
      tool.resource == resource and tool.action == action
    end)
  end

  defp offered?(%{in_loop?: false}, _actor, _tenant), do: true

  defp offered?(%{in_loop?: true, resolved: target}, actor, tenant),
    do: Ash.can?({target.resource, target.action.name}, actor, tenant: tenant, maybe_is: true)

  # The loop takes `{:ok, content}` from a tool it is handed; ash_ai's own callback also
  # returns the raw result. A governed tool must never run in the loop: the approval rule
  # keeps the loop from calling it, and this is the second wall.
  defp loop_callback(%{in_loop?: true} = tool) do
    fn arguments, context -> read(tool, arguments, context) end
  end

  defp loop_callback(%{in_loop?: false, name: name}) do
    fn _arguments, _context -> raise "#{name} is governed and cannot run inside the tool loop" end
  end

  # The names the action accepts as inputs (arguments and accepted attributes).
  defp inputs(%{resource: resource, action: action}) do
    resource
    |> Ash.Resource.Info.action_inputs(action.name)
    |> MapSet.new(&to_string/1)
  end

  # The top-level names the tool's schema has beside `input` (its query controls, its
  # primary key), and the resource's primary key for an update or destroy.
  defp controls(%{resource: resource, action: action}, req_llm) do
    keys =
      if action.type in [:update, :destroy],
        do: Enum.map(Ash.Resource.Info.primary_key(resource), &to_string/1),
        else: []

    req_llm
    |> schema_keys()
    |> Enum.map(&to_string/1)
    |> Enum.concat(keys)
    |> Enum.reject(&(&1 == "input"))
    |> MapSet.new()
  end

  defp schema_keys(%{parameter_schema: %{} = schema}) do
    case Map.get(schema, "properties") || Map.get(schema, :properties) do
      %{} = properties -> Map.keys(properties)
      _none -> []
    end
  end

  defp schema_keys(%{parameter_schema: schema}) when is_list(schema),
    do:
      Enum.flat_map(schema, fn
        {key, _spec} -> [key]
        _other -> []
      end)

  defp schema_keys(_req_llm), do: []

  defp object(arguments) when is_map(arguments), do: {:ok, arguments}
  defp object(nil), do: {:ok, %{}}
  defp object(:lost), do: {:error, [unreadable()]}

  defp object(arguments) when is_binary(arguments) do
    if String.trim(arguments) == "" do
      {:ok, %{}}
    else
      case Jason.decode(arguments) do
        {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
        {:ok, _other} -> {:error, [not_an_object()]}
        {:error, _reason} -> {:error, [not_json()]}
      end
    end
  end

  defp object(_arguments), do: {:error, [not_an_object()]}

  defp not_an_object,
    do: ~s(The arguments must be a JSON object, with the action's inputs under "input".)

  defp unreadable,
    do:
      ~s(The arguments could not be read: they were cut off or are not valid JSON. Send a JSON object, with the action's inputs under "input".)

  defp not_json,
    do:
      ~s(The arguments are not valid JSON. Send a JSON object, with the action's inputs under "input".)

  defp bad_input(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, _decoded} ->
        "`input` must be a JSON object, but it was a string holding JSON. " <>
          "Send the object itself, not a JSON-encoded string of it."

      {:error, _reason} ->
        "`input` must be a JSON object, but it was a string that is not valid JSON. " <>
          "Resend `input` as a JSON object."
    end
  end

  defp bad_input(other) do
    kind =
      cond do
        is_list(other) -> "a list"
        is_boolean(other) -> "a boolean"
        is_number(other) -> "a number"
        true -> "not an object"
      end

    "`input` must be a JSON object, but it was #{kind}. Resend `input` as a JSON object."
  end

  # The keys a refusal names: a few, each cut short, so a call cannot make its refusal (kept
  # in the journal and sent back to the model) as large as itself.
  @named_keys 5
  @named_chars 40

  defp named(keys) do
    {shown, more} = Enum.split(keys, @named_keys)

    shown
    |> Enum.map_join(", ", fn key ->
      text = inspect(key)

      if String.length(text) > @named_chars,
        do: String.slice(text, 0, @named_chars) <> "...",
        else: text
    end)
    |> then(fn text ->
      if more == [], do: text, else: text <> " and #{length(more)} more"
    end)
  end

  # No "input": the inputs may be at the top level beside the tool's own controls, but
  # only when nothing else is.
  defp flat(_tool, args) when map_size(args) == 0, do: {:ok, Map.put(args, "input", %{})}

  defp flat(tool, args) do
    controls = Map.get(tool, :controls, MapSet.new())
    names = tool |> Map.get(:inputs, MapSet.new()) |> MapSet.difference(controls)
    {inputs, rest} = Map.split(args, MapSet.to_list(names))
    stray = rest |> Map.keys() |> Enum.reject(&(&1 in controls)) |> Enum.sort()

    cond do
      stray != [] ->
        {:error,
         [
           "The arguments have top-level key(s) " <>
             named(stray) <>
             ~s( that are not inputs of this tool. Send the action's inputs as an object under "input", for example {"input": {...}}.)
         ]}

      inputs == %{} ->
        {:ok, Map.put(args, "input", %{})}

      true ->
        {:ok, Map.put(rest, "input", inputs)}
    end
  end
end
