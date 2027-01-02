# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Sealed do
  @moduledoc """
  Reads and writes a field of a package resource that the host may encrypt at rest.

  Encryption is the host's. An extension that seals an attribute (`ash_cloak`) takes the
  attribute away: what is left is a calculation of the same name that opens it, and a column
  of its own that holds the ciphertext. So the package never writes such a field with
  `Ash.Changeset.force_change_attribute/3`, nor reads it off a record, without asking here.

    * `put/4` sets a plain attribute as it always did. A sealed one is handed to the host as the
      argument of the same name, which is where a host's own sealing change looks for it
      (`change/3`, as the action's changeset is built). What no such change has taken by the
      time the action runs is given to `AshCloak.encrypt_and_set/4`, for a host that uses
      `ash_cloak` with a vault. When neither seals it the write is refused: a value is never
      dropped, and never stored in the clear.
    * `put/4` with `nil` empties the sealed column itself. There is nothing to seal, so a run
      whose key is gone can still be cancelled.
    * `given/2` is what the caller or the package gave for the field, before it is sealed.
    * `open/4` reads the field of records already stored.

  Call `put/4` while the action's changes run, not from a `before_action` hook: the host's
  sealing change has run by then.
  """

  alias Ash.Resource.Info

  @cloak AshCloak

  @doc "Whether the host took the attribute `field` of `resource` away to seal it."
  @spec sealed?(Ash.Resource.t(), atom()) :: boolean()
  def sealed?(resource, field), do: is_nil(Info.attribute(resource, field))

  @doc "Sets each of `values`, as `put/4` does."
  @spec put_all(Ash.Changeset.t(), map(), map()) :: Ash.Changeset.t()
  def put_all(changeset, values, context),
    do:
      Enum.reduce(values, changeset, fn {field, value}, acc -> put(acc, field, value, context) end)

  @doc "Sets `field` to `value` (see the moduledoc). `context` is the change's."
  @spec put(Ash.Changeset.t(), atom(), term(), map()) :: Ash.Changeset.t()
  def put(changeset, field, value, context) do
    cond do
      not sealed?(changeset.resource, field) ->
        Ash.Changeset.force_change_attribute(changeset, field, value)

      is_nil(value) ->
        empty(changeset, field)

      true ->
        hand_over(changeset, field, value, context)
    end
  end

  @doc """
  Takes back what a caller gave for the sealed `fields` as an argument of the same name, when
  the action has not used it: a host's sealing change would store it.
  """
  @spec drop(Ash.Changeset.t(), [atom()]) :: Ash.Changeset.t()
  def drop(changeset, fields) do
    sealed = Enum.filter(fields, &sealed?(changeset.resource, &1))
    %{changeset | arguments: Map.drop(changeset.arguments, sealed)}
  end

  @doc "What `changeset` was given for `field`, before it is sealed."
  @spec given(Ash.Changeset.t(), atom()) :: term()
  def given(changeset, field) do
    if sealed?(changeset.resource, field),
      do: Map.get(changeset.arguments, field),
      else: Ash.Changeset.get_attribute(changeset, field)
  end

  @doc """
  `records` of `resource` with those of `fields` that are sealed opened, read with `opts`
  (`tenant`, and the `actor` and `authorize?` of a read made for a person; by default the
  machinery's).
  """
  @spec open([Ash.Resource.record()], Ash.Resource.t(), [atom()], keyword()) ::
          {:ok, [Ash.Resource.record()]} | {:error, term()}
  def open(records, resource, fields, opts) do
    case Enum.filter(fields, &sealed?(resource, &1)) do
      [] -> {:ok, records}
      sealed -> Ash.load(records, sealed, Keyword.merge([authorize?: false], opts))
    end
  end

  @doc """
  `text`, or `nil` when `resource` seals any of `fields`: what the host keeps encrypted is not
  repeated in the clear in a log line or in a telemetry event.
  """
  @spec unless_sealed(text, Ash.Resource.t(), [atom()]) :: text | nil when text: term()
  def unless_sealed(text, resource, fields),
    do: if(Enum.any?(fields, &sealed?(resource, &1)), do: nil, else: text)

  # What a host may keep encrypted, by the resource that holds it.
  @content %{
    run: [:input, :output, :variables, :verdict, :blocked_reason, :park_evidence],
    step: [:parts],
    invocation: [:args, :result, :rejection_details]
  }

  @doc """
  Whether the host of `resource`, a run or an invocation, encrypts any content of its runs,
  their steps or their invocations. An error may quote any of it, whichever of them it is
  about: a run's variables are in the model's conversation, and the steps hold all of it. So
  on such a host an error is named by its type, everywhere (`error/3`, `result/2`).

  `false` for any other resource, a step's among them: nothing leads from it to a run. Ask
  with the run or invocation resource whose content it handles.
  """
  @spec encrypts?(Ash.Resource.t()) :: boolean()
  def encrypts?(resource) do
    extensions = Spark.extensions(resource)

    cond do
      AshAgent.Run.Dsl in extensions ->
        encrypts_any?(resource)

      AshAgent.Invocation.Dsl in extensions ->
        case AshAgent.Invocation.Info.run(resource) do
          nil -> encrypts?(nil, nil, resource)
          run -> encrypts_any?(run)
        end

      true ->
        false
    end
  end

  defp encrypts_any?(run),
    do: encrypts?(run, AshAgent.Run.Info.step(run), AshAgent.Run.Info.invocation(run))

  @doc false
  def encrypts?(run, step, invocation) do
    Enum.any?([run: run, step: step, invocation: invocation], fn {kind, resource} ->
      resource && @content[kind] -- Enum.map(Info.attributes(resource), & &1.name) != []
    end)
  end

  @doc """
  `error` for a log line of `resource`'s host: in full, or its type alone when that host
  encrypts any content (`encrypts?/1`). With a `stacktrace`, followed by the stack.
  """
  @spec error(term(), Ash.Resource.t(), Exception.stacktrace() | nil) :: String.t()
  def error(error, resource, stacktrace \\ nil) do
    cond do
      encrypts?(resource) ->
        type(error) <> if(stacktrace, do: "\n" <> stack(stacktrace), else: "")

      is_exception(error) and is_list(stacktrace) ->
        Exception.format(:error, error, stacktrace)

      is_exception(error) ->
        Exception.message(error)

      true ->
        inspect(error)
    end
  end

  @doc """
  The `result` of a step or of an invocation for a telemetry event: where the host of `resource`
  encrypts any content, an `AshAgent.Sealed.Error` that names its type stands for an exception
  (`AshAgent.OpenTelemetry.status/2` reads the type from it).
  """
  @spec result(term(), Ash.Resource.t()) :: term()
  def result({:error, error} = result, resource),
    do: if(encrypts?(resource), do: {:error, kind(error)}, else: result)

  def result(result, _resource), do: result

  @doc """
  Whether `subject`, a changeset or an action input, is what a trigger or a scheduled action of
  its resource runs, on a host that encrypts any content.
  """
  @spec for_trigger?(Ash.Changeset.t() | Ash.ActionInput.t()) :: boolean()
  def for_trigger?(%{context: %{private: %{ash_oban?: true}}, action: %{name: name}} = subject) do
    # An action the trigger's own calls in turn may be given the same context.
    subject.resource
    |> AshOban.Info.oban_triggers_and_scheduled_actions()
    |> Enum.any?(&(name in [&1.action, Map.get(&1, :on_error)])) and encrypts?(subject.resource)
  end

  def for_trigger?(_subject), do: false

  @doc """
  What `fun`, the body of a trigger's action, returns or raises. Where the host of `resource`
  encrypts any content, an error is named by its type, as `result/2` does, and its stack shows
  arities. The errors `ash_oban` looks for are left as they are. A host calls it in a generic
  action of its own that a trigger runs.

  A rollback still reaches the transaction around the call, and what was given to
  `Repo.rollback/1` is named too: an exception by its type, an atom as it is, and any other
  term as `:not_an_exception`. Anything else that is thrown or exited with may hold content: an atom is kept, a tuple is reduced to the
  atom it starts with, and any other term to `:not_an_exception`.
  """
  @spec reported(Ash.Resource.t(), (-> term())) :: term()
  def reported(resource, fun) do
    case raised(resource, fun) do
      {:error, error} = result -> if encrypts?(resource), do: {:error, name(error)}, else: result
      result -> result
    end
  end

  @doc "As `reported/2`, for what `fun` raises only."
  @spec raised(Ash.Resource.t(), (-> term())) :: term()
  def raised(resource, fun), do: if(encrypts?(resource), do: named(fun), else: fun.())

  defp named(fun) do
    fun.()
  rescue
    error -> reraise name(error), arities(__STACKTRACE__)
  catch
    # A rollback of a transaction further out, which knows it by its reference.
    :throw, {DBConnection, ref, reason} ->
      :erlang.raise(:throw, {DBConnection, ref, name(reason)}, arities(__STACKTRACE__))

    kind, reason ->
      :erlang.raise(kind, exit_kind(reason), arities(__STACKTRACE__))
  end

  # A job is rescheduled, cancelled or left alone for these. ash_oban looks for one alone, in
  # an error class or a list of it.
  @looked_for [
    Ash.Error.Changes.StaleRecord,
    AshOban.Errors.TriggerNoLongerApplies,
    AshOban.Errors.SnoozeJob,
    AshOban.Errors.CancelJob
  ]

  @doc """
  `error`, one or a list, named by its type: an `AshAgent.Sealed.Error`. One `ash_oban` looks
  for is left as it is.
  """
  @spec name(term()) :: term()
  # A hook of an action sees what went wrong as the changeset or as a list of errors.
  def name(%Ash.Changeset{errors: errors} = changeset),
    do: if(looked_for?(errors), do: changeset, else: name(errors))

  def name(error) do
    cond do
      looked_for?(error) -> error
      is_list(error) and List.improper?(error) -> kind(error)
      is_list(error) -> Enum.map(error, &kind/1)
      true -> kind(error)
    end
  end

  defp looked_for?(%module{}) when module in @looked_for, do: true
  defp looked_for?(%{errors: [error]}), do: looked_for?(error)
  defp looked_for?([error]), do: looked_for?(error)
  defp looked_for?(_error), do: false

  # `{:timeout, {GenServer, :call, arguments}}`, say: why, and not with what.
  defp exit_kind(reason) when is_tuple(reason) and is_atom(elem(reason, 0)), do: elem(reason, 0)
  defp exit_kind(reason), do: kind(reason)

  defp kind(%AshAgent.Sealed.Error{} = error), do: error
  defp kind(error) when is_exception(error), do: %AshAgent.Sealed.Error{type: type(error)}
  defp kind(reason) when is_atom(reason), do: reason
  defp kind(_term), do: :not_an_exception

  defp type(error) when is_exception(error), do: AshAgent.Storable.raised(error)
  defp type(reason) when is_atom(reason), do: inspect(reason)
  defp type(_term), do: "(not an exception)"

  @doc """
  `stacktrace` as text with arities only. A call that matched no clause carries its arguments
  in the stack, which `Exception.format_stacktrace/1` prints.
  """
  @spec stack(Exception.stacktrace()) :: String.t()
  def stack(stacktrace), do: stacktrace |> arities() |> Exception.format_stacktrace()

  defp arities(stacktrace) do
    Enum.map(stacktrace, fn
      {module, fun, args, location} when is_list(args) -> {module, fun, length(args), location}
      {fun, args, location} when is_list(args) -> {fun, length(args), location}
      entry -> entry
    end)
  end

  @doc """
  The attributes of the fragment `fragment` that the resource `dsl` no longer has, but for
  `sealable`, for a verifier: the package reads them where they cannot be opened.
  """
  @spec unsealable(map(), module(), [atom()]) :: [atom()]
  def unsealable(dsl, fragment, sealable) do
    kept = MapSet.new(Info.attributes(dsl), & &1.name)

    for %{name: name} <- Info.attributes(fragment.spark_dsl_config()),
        name not in sealable and name not in kept,
        do: name
  end

  # --- sealing -------------------------------------------------------------

  defp empty(changeset, field) do
    changeset = %{changeset | arguments: Map.delete(changeset.arguments, field)}

    case column(changeset.resource, field) do
      nil -> Ash.Changeset.add_error(changeset, unsealed(field))
      column -> Ash.Changeset.force_change_attribute(changeset, column, nil)
    end
  end

  # The column the calculation opens.
  defp column(resource, field) do
    with %{calculation: {_module, opts}} <- Info.calculation(resource, field),
         column when is_atom(column) and not is_nil(column) <- opts[:field],
         %{} <- Info.attribute(resource, column) do
      column
    else
      _not_sealed_as_known -> nil
    end
  end

  defp hand_over(changeset, field, value, context) do
    case cast(changeset.resource, field, value) do
      {:ok, value} ->
        # The action need not declare the argument, so it is not set with
        # `Ash.Changeset.set_argument/3`; one it does not declare is not shown by `inspect/1`.
        %{changeset | arguments: Map.put(changeset.arguments, field, value)}
        |> Ash.Changeset.before_action(&seal_left(&1, field, context))

      :error ->
        # The value is not named: it is what the host seals.
        Ash.Changeset.add_error(changeset, field: field, message: "is invalid")
    end
  end

  # An attribute's value is cast and checked as it is set; so is this.
  defp cast(resource, field, value) do
    with %{type: type, constraints: constraints} <- Info.calculation(resource, field),
         {:ok, value} <- Ash.Type.cast_input(type, value, constraints),
         {:ok, value} <- Ash.Type.apply_constraints(type, value, constraints) do
      {:ok, value}
    else
      _invalid -> :error
    end
  end

  defp seal_left(changeset, field, context) do
    case Map.fetch(changeset.arguments, field) do
      :error ->
        changeset

      {:ok, value} ->
        # Reached by name: this package does not depend on it.
        args = [changeset, field, value, context]

        if cloaked?(changeset.resource),
          do: apply(@cloak, :encrypt_and_set, args),
          else: Ash.Changeset.add_error(changeset, unsealed(field))
    end
  end

  defp cloaked?(resource), do: @cloak in Spark.extensions(resource)

  defp unsealed(field),
    do:
      Ash.Error.Changes.InvalidChanges.exception(
        fields: [field],
        message: "the resource has no attribute #{field}, and nothing seals it"
      )
end
