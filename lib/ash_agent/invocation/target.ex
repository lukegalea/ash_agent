# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Invocation.Target do
  @moduledoc """
  The action an invocation runs: how its name resolves, how its arguments are checked
  before it runs, and how it is run.

  ## Naming

  A target is written `"<resource module>.<action>"`, for example
  `"MyClinic.Credentials.Credential.activate"`. It resolves only to a resource module that
  is already loaded, to one of its actions, and only if that action has an effects
  declaration (`AshAgent.Effects`): a target with no declaration cannot be governed,
  because nothing says whether it needs approval or reaches outside the application.

  ## Arguments

  `args` is a map of the action's inputs, as JSON would carry them. For an update or a
  destroy it also carries the subject's primary key (`"id"` for most resources), which
  names the record and is not an input. `prepare/3` checks them without running the
  action or any of its changes: every key is an input or the primary key, every value
  casts to its input's type, every required argument is present, and the subject exists.

  ## Pre-checking

  A live request that fits its inputs is then checked against the action itself, as the
  principal it will execute as, by `precheck/3`: the action's own changes and
  validations — including a state machine's transition check — and the principal's
  authority over exactly that change. What either would refuse is refused at request
  time, before anyone is asked to approve it; execution checks it all again.
  """

  alias AshAgent.Effects.Effect
  alias AshAgent.Invocation.{Dispatch, SubjectUnreachable, Ungoverned}

  @typedoc "A resolved target."
  @type t :: %{
          resource: Ash.Resource.t(),
          action: Ash.Resource.Actions.action(),
          effect: Effect.t()
        }
  @typedoc """
  One error of a checked request: what is wrong (`message`), the input it is about
  (`path`), and, for an input the action does not take, the closest name it does
  (`did_you_mean`).
  """
  @type error :: %{
          required(:message) => String.t(),
          optional(:path) => String.t(),
          optional(:did_you_mean) => String.t()
        }

  @doc "Resolves `name` to its resource, action and effects declaration."
  @spec resolve(String.t()) :: {:ok, t()} | {:error, String.t()}
  def resolve(name) when is_binary(name) do
    with [module_name, action_name] <- split(name),
         {:ok, resource} <- resource(module_name),
         {:ok, action} <- action(resource, action_name),
         {:ok, effect} <- effect(resource, action) do
      {:ok, %{resource: resource, action: action, effect: effect}}
    else
      :error ->
        {:error, "#{inspect(name)} is not a target: write it as \"Resource.Module.action\""}

      {:error, message} ->
        {:error, message}
    end
  end

  def resolve(name), do: {:error, "#{inspect(name)} is not a target name"}

  @doc "Whether the target `name` names reaches outside: false only when it resolves and declares `open_world?: false`."
  @spec outside?(String.t()) :: boolean()
  def outside?(name) do
    case resolve(name) do
      {:ok, %{effect: effect}} -> effect.open_world? != false
      {:error, _unresolvable} -> false
    end
  end

  @doc "Whether the target `name` names is declared `changes_access?: true`: false when it does not resolve."
  @spec changes_access?(String.t()) :: boolean()
  def changes_access?(name), do: flagged?(name, :changes_access?)

  @doc "Whether the target `name` names is declared `migration?: true`: false when it does not resolve."
  @spec migration?(String.t()) :: boolean()
  def migration?(name), do: flagged?(name, :migration?)

  defp flagged?(name, flag) do
    case resolve(name) do
      {:ok, %{effect: effect}} -> Map.fetch!(effect, flag)
      {:error, _unresolvable} -> false
    end
  end

  @doc "The target name of `action` on `resource`."
  @spec name(Ash.Resource.t(), atom()) :: String.t()
  def name(resource, action), do: "#{inspect(resource)}.#{action}"

  @doc """
  The target's digest: SHA-256 over the canonical JSON of its input schema, as ash_ai
  renders it for a model, and its effects declaration. A change to either changes it.
  """
  @spec digest(t()) :: String.t()
  def digest(%{resource: resource, action: action, effect: effect}) do
    AshAgent.Digest.sha256_hex(%{
      "input_schema" => AshAi.Tool.Schema.for_action(nil, resource, action),
      "effects" => Effect.to_map(effect)
    })
  end

  @doc """
  Checks `args` against the target's inputs without running it.

  Returns `{:ok, prepared}` with the cast inputs and, for an update or a destroy, the
  subject record, or `{:error, errors}` with one error per input that does not fit.

  The subject is read as the caller: `opts` carry the request's `actor`, `tenant`,
  `authorize?` and `context`. A record the caller cannot read gets the same message as
  one that does not exist, so a request tells its caller nothing about records outside
  what they may read, not even whether one exists. Whether the executing principal may
  act on the subject is decided by `precheck/3`, and again when the target runs.
  """
  @spec prepare(t(), map(), keyword()) ::
          {:ok, %{inputs: map(), subject: Ash.Resource.record() | nil}}
          | {:error, [error()]}
  def prepare(%{resource: resource, action: action}, args, opts) when is_map(args) do
    args = Map.new(args, fn {key, value} -> {to_string(key), value} end)
    {pk, inputs} = Map.split(args, primary_key_names(resource, action))

    with {:ok, cast} <- cast_inputs(resource, action, inputs),
         {:ok, subject} <- subject(resource, action, pk, opts) do
      {:ok, %{inputs: cast, subject: subject}}
    end
  end

  def prepare(_target, _args, _opts), do: {:error, [%{message: "args must be a map"}]}

  @doc """
  Checks a prepared request (`prepare/3`) against the target's action, without running
  it.

  The real input is built as `opts[:actor]`, in `opts[:tenant]`:
  `Ash.Changeset.for_create/4`, `for_update/4` or `for_destroy/4` on the subject, or
  `Ash.ActionInput.for_action/4` for a generic action. Building it runs the action's
  changes and validations — including a state machine's transition check — but no
  before or after hooks: this is a check, not a dry run. A build that fails is
  `{:error, :invalid_request, errors}`, one error per input it is about. An action
  guarded by `AshAgent.Validations.Governed` refuses every build that is not its own
  invocation running it; that refusal is expected here — the invocation this request
  would create is what will satisfy it — so it is not an error.

  A build that holds is asked `Ash.can?` as the same actor: either the principal may
  make exactly this change or not. A refusal is `{:error, :not_permitted, errors}`
  whose message is always "not permitted": never why, and never whether a record
  exists, like the caller's own read of the subject in `prepare/3`.

  A read is not prechecked (`:ok`): it has no changes or validations, and nothing is
  decided about its records until it runs.
  """
  @spec precheck(t(), %{inputs: map(), subject: Ash.Resource.record() | nil}, keyword()) ::
          :ok | {:error, :invalid_request | :not_permitted, [error()]}
  def precheck(%{action: %{type: :read}}, _prepared, _opts), do: :ok

  def precheck(target, prepared, opts) do
    case build(target, prepared, opts) do
      {:error, errors} ->
        {:error, :invalid_request, errors}

      built ->
        if Ash.can?(built, opts[:actor], Keyword.take(opts, [:tenant])),
          do: :ok,
          else: {:error, :not_permitted, [%{message: "not permitted"}]}
    end
  end

  defp build(
         %{resource: resource, action: %{type: :create, name: name}},
         %{inputs: inputs},
         opts
       ),
       do: check(Ash.Changeset.for_create(resource, name, inputs, opts))

  defp build(
         %{resource: _resource, action: %{type: :update, name: name}},
         %{inputs: inputs, subject: subject},
         opts
       ),
       do: check(Ash.Changeset.for_update(subject, name, inputs, opts))

  defp build(
         %{resource: _resource, action: %{type: :destroy, name: name}},
         %{inputs: inputs, subject: subject},
         opts
       ),
       do: check(Ash.Changeset.for_destroy(subject, name, inputs, opts))

  defp build(
         %{resource: resource, action: %{type: :action, name: name}},
         %{inputs: inputs},
         opts
       ),
       do: check(Ash.ActionInput.for_action(resource, name, inputs, opts))

  # The ungoverned refusal is the action guarding its own door: at request time no
  # invocation exists to satisfy it, and at execution one will. So is a posture change
  # refused for want of the approval a four-eyes target at the floor is asking for
  # (`AshAgent.Approval.Validations.PostureChange`); the claim checks it again with the
  # approval in hand. Every other error the build made is the request's.
  defp check(built) do
    awaited = awaited_refusals(built)
    errors = Enum.reject(built.errors, &(&1.__struct__ in awaited))

    if errors == [],
      do: built,
      else: {:error, field_errors(errors)}
  end

  defp awaited_refusals(%{resource: resource, action: action}) do
    case AshAgent.Effects.Info.effect(resource, action.name) do
      %{approval: :four_eyes, posture_floor?: true} ->
        [Ungoverned, AshAgent.Approval.PostureChangeRefused]

      _other ->
        [Ungoverned]
    end
  end

  defp field_errors(errors),
    do: Enum.map(errors, &maybe_put(%{message: words(&1)}, :path, path(&1)))

  # A business rule's reason is not in its exception's message, which may be logged.
  defp words(%AshAgent.BusinessError{reason: reason} = error) when is_binary(reason),
    do: "#{Exception.message(error)} (#{AshAgent.Storable.mark(reason)})"

  defp words(error), do: Exception.message(error)

  # The input an error is about, as one name: the path Ash gave it, and the field at
  # the end of it. Not every error is about an input.
  defp path(error) do
    path = List.wrap(Map.get(error, :path))
    field = field_of(error)

    cond do
      is_nil(field) and path == [] -> nil
      is_nil(field) -> Enum.join(path, ".")
      true -> Enum.join(path ++ [field], ".")
    end
  end

  defp field_of(error) do
    case Map.get(error, :field) do
      nil -> error |> Map.get(:fields) |> List.wrap() |> List.first()
      field -> field
    end
  end

  @doc """
  The preconditions captured with a request: the subject's `version_number`, when the
  subject has one. An approval bound to them goes stale when the subject changes.
  """
  @spec preconditions(t(), Ash.Resource.record() | nil) :: [map()]
  def preconditions(_target, nil), do: []

  def preconditions(%{resource: resource}, subject) do
    if Ash.Resource.Info.attribute(resource, :version_number) do
      [
        %{
          "resource" => inspect(resource),
          "id" => primary_key_string(resource, subject),
          "version_number" => subject.version_number
        }
      ]
    else
      []
    end
  end

  @doc """
  `preconditions` as their records stand now: each entry with its record's current
  `version_number`, or `nil` when the record is gone. An entry that names no `version_number`
  (the agent version a `delegate` call is bound to, which is checked when its run starts) is
  returned as it is. Read without authorization, in
  `opts[:tenant]`: the machinery checking what a request depends on, not a person
  reading.
  """
  @spec current_preconditions([map()], keyword()) :: [map()]
  def current_preconditions(preconditions, opts) do
    Enum.map(preconditions, fn
      %{"resource" => name, "id" => id, "version_number" => _captured} = precondition ->
        Map.put(precondition, "version_number", current_version(name, id, opts))

      bound ->
        bound
    end)
  end

  defp current_version(name, id, opts) do
    with {:ok, resource} <- resource(name),
         names = Ash.Resource.Info.primary_key(resource),
         values = String.split(id, ",", parts: length(names)),
         {:ok, %{version_number: version}} <-
           resource
           |> Ash.Query.do_filter(Enum.zip(names, values))
           |> Ash.read_one(tenant: opts[:tenant], authorize?: false) do
      version
    else
      _gone -> nil
    end
  end

  @doc """
  Runs the target with `args` as `opts[:actor]`, authorized, and returns a JSON-ready
  summary of what it returned, or the `AshAgent.Invocation.Dispatch` it returned when it
  handed the work on. `opts` are passed to the action (`actor`, `tenant`, `context`),
  except `:preconditions`.

  `{:not_run, reason}` when it refused before the action started, so nothing it does
  happened: the inputs do not build a valid action (`reason` is the error), the subject
  is gone or out of the actor's reach (as `reach/3` says), or, when `opts[:preconditions]`
  names the subject, the subject as read here has another `version_number` than the
  precondition captured (`:subject_changed`). That comparison is made on the very record
  the action then writes, so a host whose updates carry `optimistic_lock(:version_number)`
  writes only the version that was approved. `{:error, error}` is an error from the
  action once it started.
  """
  @spec run(t(), map(), keyword()) ::
          {:ok, map() | Dispatch.t()} | {:not_run, term()} | {:error, term()}
  def run(%{resource: resource, action: action}, args, opts) do
    args = Map.new(args, fn {key, value} -> {to_string(key), value} end)
    {pk, inputs} = Map.split(args, primary_key_names(resource, action))
    {preconditions, opts} = Keyword.pop(opts, :preconditions, [])
    opts = Keyword.put(opts, :authorize?, true)

    resource
    |> run_action(action, pk, inputs, Keyword.put(opts, :preconditions, preconditions))
    |> case do
      {:ok, %Dispatch{} = dispatch} -> {:ok, dispatch}
      {:ok, value} -> {:ok, summarize(value)}
      :ok -> {:ok, %{}}
      {:not_run, reason} -> {:not_run, reason}
      {:error, error} -> {:error, error}
    end
  end

  @typedoc "What a target's `reconcile_with` action found."
  @type found :: %{
          outcome: :succeeded | :not_found | :unknown,
          effect_ref: String.t() | nil,
          effect_system: String.t() | nil
        }

  @doc """
  Runs the target's `reconcile_with` action, as `opts[:actor]` and authorized, to find
  out whether the effect of a call whose outcome was lost happened.

  The action gets those of `args` that are its inputs, plus `invocation_key` when it has
  an input of that name (an outside service that took the key as its idempotency key
  can be asked by it); `opts[:context]` carries the invocation under `:ash_agent`, as for
  the target. What it returns is read as:

    * a `:read` action: a record found means the effect happened, and its primary key is
      the effect's reference; none found means it did not;
    * a generic action: `:succeeded`, `:not_found` or `:unknown` (as an atom or a
      string), or a map with that as `outcome` and optionally `effect_ref` and
      `effect_system`. Anything else is `:unknown`.

  `{:error, :no_reconcile_with}` when the target declares none.
  """
  @spec lookup(t(), String.t(), map(), keyword()) :: {:ok, found()} | {:error, term()}
  def lookup(%{resource: resource, effect: %{reconcile_with: name}}, key, args, opts)
      when not is_nil(name) do
    action = Ash.Resource.Info.action(resource, name)
    inputs = lookup_inputs(resource, action, key, args)
    opts = Keyword.put(opts, :authorize?, true)

    case action.type do
      :read ->
        resource
        |> Ash.Query.for_read(name, inputs, opts)
        |> Ash.Query.limit(1)
        |> Ash.read()
        |> case do
          {:ok, [record | _]} ->
            {:ok, found(:succeeded, primary_key_string(resource, record), nil)}

          {:ok, []} ->
            {:ok, found(:not_found, nil, nil)}

          {:error, error} ->
            {:error, error}
        end

      :action ->
        resource
        |> Ash.ActionInput.for_action(name, inputs, opts)
        |> Ash.run_action()
        |> case do
          {:ok, value} -> {:ok, interpret(value)}
          {:error, error} -> {:error, error}
        end
    end
  end

  def lookup(_target, _key, _args, _opts), do: {:error, :no_reconcile_with}

  defp lookup_inputs(resource, action, key, args) do
    fields = input_fields(resource, action)
    args = Map.new(args, fn {name, value} -> {to_string(name), value} end)

    args
    |> Map.take(Map.keys(fields))
    |> then(fn inputs ->
      if Map.has_key?(fields, "invocation_key"),
        do: Map.put(inputs, "invocation_key", key),
        else: inputs
    end)
  end

  defp interpret(%{} = found) do
    get = fn name -> Map.get(found, name, Map.get(found, to_string(name))) end
    found(outcome(get.(:outcome)), string(get.(:effect_ref)), string(get.(:effect_system)))
  end

  defp interpret(outcome), do: found(outcome(outcome), nil, nil)

  defp outcome(outcome) when outcome in [:succeeded, "succeeded"], do: :succeeded
  defp outcome(outcome) when outcome in [:not_found, "not_found"], do: :not_found
  defp outcome(_outcome), do: :unknown

  defp found(outcome, ref, system),
    do: %{outcome: outcome, effect_ref: ref, effect_system: system}

  defp string(nil), do: nil
  defp string(value), do: to_string(value)

  defp run_action(resource, %{type: :create, name: name}, _pk, inputs, opts) do
    resource |> Ash.Changeset.for_create(name, inputs, action_opts(opts)) |> start(&Ash.create/1)
  end

  defp run_action(resource, %{type: :update, name: name}, pk, inputs, opts) do
    with {:ok, record} <- subject_as_approved(resource, pk, opts) do
      record
      |> Ash.Changeset.for_update(name, inputs, action_opts(opts))
      |> start(&Ash.update/1)
    end
  end

  defp run_action(resource, %{type: :destroy, name: name}, pk, inputs, opts) do
    with {:ok, record} <- subject_as_approved(resource, pk, opts) do
      record
      |> Ash.Changeset.for_destroy(name, inputs, action_opts(opts))
      |> start(&Ash.destroy(&1, return_destroyed?: true))
    end
  end

  defp run_action(resource, %{type: :action, name: name}, _pk, inputs, opts) do
    resource
    |> Ash.ActionInput.for_action(name, inputs, action_opts(opts))
    |> start(&Ash.run_action/1)
  end

  defp run_action(resource, %{type: :read, name: name}, _pk, inputs, opts) do
    resource |> Ash.Query.for_read(name, inputs, action_opts(opts)) |> start(&Ash.read/1)
  end

  defp action_opts(opts), do: Keyword.delete(opts, :preconditions)

  # An action that is invalid as built is refused before any of it runs: none of its
  # hooks, and so none of its effect, has happened.
  defp start(%{valid?: false} = built, run) do
    case run.(built) do
      {:error, error} -> {:not_run, error}
      other -> other
    end
  end

  defp start(built, run), do: run.(built)

  # The subject the action will write, refused before it runs when it is out of reach,
  # gone, or not the version a precondition captured.
  defp subject_as_approved(resource, pk, opts) do
    with {:ok, record} <- reach(resource, pk, opts),
         :ok <- as_captured(resource, record, opts[:preconditions]) do
      {:ok, record}
    else
      {:error, error} -> {:not_run, error}
      {:not_run, reason} -> {:not_run, reason}
    end
  end

  defp as_captured(resource, record, [_ | _] = preconditions) do
    name = inspect(resource)
    id = primary_key_string(resource, record)

    case Enum.find(preconditions, &(&1["resource"] == name and &1["id"] == id)) do
      %{"version_number" => version} ->
        if Map.get(record, :version_number) == version,
          do: :ok,
          else: {:not_run, :subject_changed}

      _none ->
        :ok
    end
  end

  defp as_captured(_resource, _record, _none), do: :ok

  defp get(resource, pk, opts) do
    resource
    |> Ash.Query.do_filter(pk_filter(resource, pk))
    |> Ash.read_one(Keyword.take(opts, [:actor, :tenant, :authorize?, :context]))
    |> case do
      {:ok, nil} -> {:error, Ash.Error.Query.NotFound.exception(resource: resource)}
      other -> other
    end
  end

  # The subject as the running actor reads it. When they cannot, whether the record is
  # still there decides the refusal: gone is a request that no longer fits (`NotFound`,
  # invalid), there but out of reach is the actor refused (`SubjectUnreachable`,
  # forbidden). Only the executor sees which; the request never learns more than that the
  # run failed.
  defp reach(resource, pk, opts) do
    case get(resource, pk, opts) do
      {:error, %Ash.Error.Query.NotFound{}} ->
        exists? =
          resource
          |> Ash.Query.do_filter(pk_filter(resource, pk))
          |> Ash.exists?(Keyword.take(opts, [:tenant, :context]) ++ [authorize?: false])

        if exists?,
          do:
            {:error, Ash.Error.to_error_class(SubjectUnreachable.exception(resource: resource))},
          else:
            {:error,
             Ash.Error.to_error_class(Ash.Error.Query.NotFound.exception(resource: resource))}

      other ->
        other
    end
  end

  # What is recorded as the result: enough to find what the target touched, never the
  # whole record, which may carry content the invocation was not asked to keep.
  defp summarize(%{__struct__: resource} = record) do
    if Ash.Resource.Info.resource?(resource),
      do: %{"resource" => inspect(resource), "id" => primary_key_string(resource, record)},
      else: %{"value" => inspect(record)}
  end

  defp summarize(records) when is_list(records),
    do: %{"values" => Enum.map(records, &summarize/1)}

  defp summarize(value) do
    %{"value" => AshAgent.Digest.canonical(value)}
  rescue
    ArgumentError -> %{"value" => inspect(value)}
  end

  # --- resolving ---------------------------------------------------------------------

  defp split(name) do
    case String.split(name, ".") do
      [_one] -> :error
      parts -> [parts |> Enum.drop(-1) |> Enum.join("."), List.last(parts)]
    end
  end

  # Law: never create an atom from a caller's string. A target names code that is
  # already loaded, so its module and action atoms already exist.
  defp resource(module_name) do
    module = String.to_existing_atom("Elixir." <> module_name)

    if Ash.Resource.Info.resource?(module),
      do: {:ok, module},
      else: {:error, "#{module_name} is not an Ash resource"}
  rescue
    ArgumentError -> {:error, "#{module_name} is not an Ash resource"}
  end

  defp action(resource, action_name) do
    case Ash.Resource.Info.action(resource, String.to_existing_atom(action_name)) do
      nil -> {:error, "#{inspect(resource)} has no action #{action_name}"}
      action -> {:ok, action}
    end
  rescue
    ArgumentError -> {:error, "#{inspect(resource)} has no action #{action_name}"}
  end

  defp effect(resource, action) do
    case AshAgent.Effects.Info.effect(resource, action.name) do
      nil ->
        {:error,
         "#{name(resource, action.name)} declares no effects, so it cannot be invoked; " <>
           "declare it in the resource's `effects` section"}

      effect ->
        {:ok, effect}
    end
  end

  # --- checking arguments ------------------------------------------------------------

  defp primary_key_names(resource, %{type: type}) when type in [:update, :destroy],
    do: resource |> Ash.Resource.Info.primary_key() |> Enum.map(&Atom.to_string/1)

  defp primary_key_names(_resource, _action), do: []

  defp cast_inputs(resource, action, inputs) do
    fields = input_fields(resource, action)

    {cast, errors} =
      Enum.reduce(inputs, {%{}, []}, fn {key, value}, {cast, errors} ->
        case Map.fetch(fields, key) do
          {:ok, field} -> cast_one(field, value, cast, errors)
          :error -> {cast, [unknown(action, fields, key) | errors]}
        end
      end)

    missing =
      for {key, field} <- fields, field.required?, not Map.has_key?(inputs, key) do
        %{path: key, message: "#{key} is required"}
      end

    case Enum.reverse(errors) ++ Enum.sort_by(missing, & &1.message) do
      [] -> {:ok, cast}
      errors -> {:error, errors}
    end
  end

  defp cast_one(field, value, cast, errors) do
    with {:ok, value} <- Ash.Type.cast_input(field.type, value, field.constraints),
         {:ok, value} <- Ash.Type.apply_constraints(field.type, value, field.constraints) do
      {Map.put(cast, field.name, value), errors}
    else
      _ ->
        {cast,
         [
           %{path: field.name, message: "#{field.name} is not a valid #{inspect(field.type)}"}
           | errors
         ]}
    end
  end

  # An input the action does not take, with the closest name it does when one is close
  # enough to be what the caller meant: the Jaro distance Ash's own unknown-input
  # error reads, at least four fifths alike.
  defp unknown(action, fields, key) do
    %{path: key, message: "#{key} is not an input of #{action.name}"}
    |> maybe_put(:did_you_mean, did_you_mean(fields, key))
  end

  defp did_you_mean(fields, key) do
    case fields
         |> Map.keys()
         |> Enum.map(&{&1, String.jaro_distance(&1, key)})
         |> Enum.sort_by(fn {name, alike} -> {-alike, name} end) do
      [{name, alike} | _] when alike >= 0.8 -> name
      _nothing_close -> nil
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # The action's arguments, plus the attributes it accepts. On a create, an accepted
  # attribute that cannot be nil and has no default is required; on other actions an
  # accepted attribute is optional.
  defp input_fields(resource, action) do
    arguments =
      for argument <- action.arguments, argument.public? do
        {Atom.to_string(argument.name),
         %{
           name: Atom.to_string(argument.name),
           type: argument.type,
           constraints: argument.constraints,
           required?: not argument.allow_nil? and is_nil(argument.default)
         }}
      end

    accepted =
      for name <- Map.get(action, :accept, []),
          attribute = Ash.Resource.Info.attribute(resource, name) do
        {Atom.to_string(name),
         %{
           name: Atom.to_string(name),
           type: attribute.type,
           constraints: attribute.constraints,
           required?:
             action.type == :create and not attribute.allow_nil? and is_nil(attribute.default) and
               not attribute.generated? and name not in Map.get(action, :allow_nil_input, [])
         }}
      end

    Map.new(accepted ++ arguments)
  end

  defp subject(resource, %{type: type}, pk, opts) when type in [:update, :destroy] do
    names = Ash.Resource.Info.primary_key(resource)

    if Enum.all?(names, &Map.has_key?(pk, Atom.to_string(&1))) do
      case get(resource, pk, opts) do
        {:ok, record} ->
          {:ok, record}

        {:error, _not_found_or_forbidden} ->
          {:error, [%{message: "the record to act on was not found"}]}
      end
    else
      {:error, [%{message: "#{Enum.join(names, ", ")} must name the record to act on"}]}
    end
  end

  defp subject(_resource, _action, _pk, _opts), do: {:ok, nil}

  defp pk_filter(resource, pk) do
    for name <- Ash.Resource.Info.primary_key(resource) do
      {name, Map.get(pk, Atom.to_string(name))}
    end
  end

  defp primary_key_string(resource, record) do
    resource
    |> Ash.Resource.Info.primary_key()
    |> Enum.map_join(",", &to_string(Map.get(record, &1)))
  end
end
