# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Loop do
  @moduledoc """
  Loop discipline for a run, as one opt-in call for a host's
  `c:AshAgent.Runtime.prepare_messages/2`.

      defmodule MyApp.Runtime do
        @behaviour AshAgent.Runtime

        @impl true
        def loop_options(version, run, caller), do: ...

        @impl true
        def prepare_messages(_run, messages),
          do: AshAgent.Loop.prepare_messages(messages, context_window: 262_144)
      end

  Before each model call the step hands the run's conversation to the callback. This
  module does three things with it:

    1. **Fold** (`AshAgent.Loop.Fold`): when the prompt passes a share of the context
       window, old tool results are shortened. Skipped when no `:context_window` is
       given.
    2. **Guards** (`AshAgent.Loop.Guards`): the conversation is read for loops and
       stalls. What they find becomes steering notes.
    3. **Steering:** the notes, plus a nudge when the window is half full, are added
       as one last user message. The note is not recorded on the run: the next call
       gets a fresh one, and nothing before it changes, so a provider's prompt cache
       prefix is untouched.

  A hard limit (`AshAgent.Loop.Guards` lists them) fails the run before the call is
  made: `{:fail, :permanent, code, reason}`, with the guard's code (`loop_repeat`,
  `no_progress_reading`, `rerun_failing`) as the run's `error_code`.

  Emits `[:ash_agent, :loop, :guard]` with `%{notes: count, context_used: fraction}`
  and `%{fail: nil | {code, reason}, stats: map}`.

  ## Options

    * `:context_window`: the model's window in tokens. Fold and the nudge are off
      without it;
    * `:nudge_at`: fraction of the window that adds the nudge, default `0.5`;
    * `:guards`: options for `AshAgent.Loop.Guards`, or `false` to turn the guards
      off;
    * `:fold`: options for `AshAgent.Loop.Fold`.
  """

  require Logger

  alias AshAgent.Loop.{Fold, Guards}

  @type result :: %{
          messages: [map()],
          notes: [String.t()],
          fail: nil | {String.t(), String.t()},
          stats: map(),
          context_used: float() | nil
        }

  @doc """
  The callback's answer: `{:ok, messages}` to call the model with, or
  `{:fail, :permanent, code, reason}` to fail the run. On an unexpected error inside the
  fold or the guards it fails the run too (`loop_guard_error`): the messages never go
  through unguarded.
  """
  @spec prepare_messages([map()], keyword()) ::
          {:ok, [map()]} | {:fail, :permanent, String.t(), String.t()}
  def prepare_messages(messages, opts \\ []) do
    case prepare(messages, opts) do
      %{fail: {code, reason}} -> {:fail, :permanent, code, reason}
      %{messages: prepared} -> {:ok, prepared}
    end
  end

  @doc "Folds, guards and steers `messages`; the parts of `prepare_messages/2`, as a map."
  @spec prepare([map()], keyword()) :: result()
  def prepare(messages, opts \\ []) when is_list(messages) do
    window = Keyword.get(opts, :context_window)

    folded =
      if window, do: Fold.fold(messages, window, Keyword.get(opts, :fold, [])), else: messages

    verdict =
      case Keyword.get(opts, :guards, []) do
        false -> %{notes: [], fail: nil, stats: %{}}
        guard_opts -> Guards.evaluate(folded, guard_opts)
      end

    used = if window, do: Fold.tokens(folded) / window, else: nil
    nudge_at = Keyword.get(opts, :nudge_at, 0.5)
    notes = if used && used >= nudge_at, do: verdict.notes ++ [nudge(used)], else: verdict.notes

    :telemetry.execute(
      [:ash_agent, :loop, :guard],
      %{notes: length(notes), context_used: used || 0.0},
      %{fail: verdict.fail, stats: verdict.stats}
    )

    %{
      messages: steer(folded, notes),
      notes: notes,
      fail: verdict.fail,
      stats: verdict.stats,
      context_used: used
    }
  rescue
    error ->
      # A guard that cannot read the conversation is not a guard that found nothing: the run
      # stops before the model call. The log and the reason name the kind of error, not its
      # message, which can quote the conversation.
      Logger.error(
        "ash_agent loop: prepare failed, run stopped: #{inspect(error.__struct__)}\n" <>
          Exception.format_stacktrace(__STACKTRACE__)
      )

      %{
        messages: messages,
        notes: [],
        fail: {"loop_guard_error", "the loop guards failed: #{inspect(error.__struct__)}"},
        stats: %{},
        context_used: nil
      }
  end

  defp nudge(used) do
    "Your context is #{round(used * 100)}% full. Read line ranges and search instead of whole " <>
      "files; older tool results will be shortened."
  end

  defp steer(messages, []), do: messages

  defp steer(messages, notes) do
    note = "<steering>\n" <> Enum.map_join(notes, "\n", &("- " <> &1)) <> "\n</steering>"
    messages ++ [ReqLLM.Context.user(note)]
  end
end
