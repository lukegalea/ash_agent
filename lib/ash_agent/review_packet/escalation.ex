# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.ReviewPacket.Escalation do
  @moduledoc """
  The escalation and questions sections of a review packet, as pure rules over what a host
  has read about the approval task: its events and the tasks opened for it.

  An event is a map with `kind`, `data` (a string-keyed map or nil) and `inserted_at`; a task
  is a map with `node_id`, `status`, `outcome`, `comment`, `updated_at`, `decided_by_id` and
  `due_at`.
  """

  @kinds [
    :timer_fired,
    :task_escalated,
    :task_claimed,
    :task_completed,
    :escalation_reached_nobody,
    :escalation_failed,
    :notice_undelivered,
    :notice_failed
  ]

  @doc "The event kinds the escalation section reads, for the host's query."
  @spec kinds() :: [atom()]
  def kinds, do: @kinds

  @doc """
  What was recorded about escalating the task, one entry per fact: whom it added, that it
  reached nobody or failed, and whether the people were told. An escalation answered by the
  resolver writes a `:task_escalated` and a `:timer_fired` with one key; the first says whom it
  added, so the second is not shown again. A `:timer_fired` with no such partner was written
  before escalations added people, and reads as it always did. `events` are in time order.
  """
  @spec events([map()]) :: [%{at: term(), kind: term()}]
  def events(events) do
    escalated_keys =
      for %{kind: :task_escalated, data: %{"key" => key}} <- events, into: MapSet.new(), do: key

    for event <- events,
        kind = kind(event.kind, event.data || %{}, escalated_keys),
        kind != nil,
        do: %{at: event.inserted_at, kind: kind}
  end

  # Escalation only adds people. On a claimed task the people added cannot act until the
  # holder delegates to one of them, so the line says it was held.
  defp kind(:task_escalated, %{"held_by" => %{}} = data, _keys),
    do: {:escalated_while_held, length(data["added"] || [])}

  defp kind(:task_escalated, data, _keys),
    do: {:escalated, length(data["added"] || [])}

  # A claim or decision by someone who could act only because an escalation added them.
  defp kind(:task_claimed, %{"authority" => "escalation"}, _keys),
    do: :claimed_on_escalation

  defp kind(:task_completed, %{"authority" => "escalation"}, _keys),
    do: :decided_on_escalation

  defp kind(kind, _data, _keys) when kind in [:task_claimed, :task_completed],
    do: nil

  defp kind(:escalation_reached_nobody, _data, _keys), do: :reached_nobody

  defp kind(:escalation_failed, %{"timer_kind" => "escalate"}, _keys), do: :failed

  defp kind(:notice_undelivered, %{"notice" => "escalated"}, _keys), do: :not_delivered

  defp kind(:notice_failed, %{"notice" => "escalated"}, _keys), do: :notice_failed

  defp kind(:timer_fired, %{"timer_kind" => "escalate"} = data, keys) do
    case data do
      %{"handler" => "signal"} ->
        :signalled

      # Before escalations added people, a host without a handler fired with "none".
      %{"handler" => "none"} ->
        :reached_nobody

      %{"key" => key} when is_binary(key) ->
        if MapSet.member?(keys, key), do: nil, else: :escalated

      _legacy ->
        :escalated
    end
  end

  defp kind(_kind, _data, _keys), do: nil

  @doc """
  An approver's requests for more information, each with the answer the requester gave to the
  task opened for it (the next information task), oldest first. `tasks` are the approval tasks
  (`approval_node`) and the information tasks of one request, in time order.
  """
  @spec questions([map()], String.t()) :: [map()]
  def questions(tasks, approval_node) do
    {asked, answers} = Enum.split_with(tasks, &(&1.node_id == approval_node))
    asked = Enum.filter(asked, &(&1.status == :completed and &1.outcome == "request_info"))

    asked
    |> Enum.with_index()
    |> Enum.map(fn {task, index} ->
      answer = Enum.at(answers, index)

      %{
        question: task.comment,
        asked_at: task.updated_at,
        asked_by_id: task.decided_by_id,
        answer: answer && answer.status == :completed && answer.comment,
        answered_at: answer && answer.status == :completed && answer.updated_at,
        due_at: answer && answer.due_at
      }
    end)
  end
end
