# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.VerifyWithTransactionTest do
  @moduledoc """
  A review action `AshAgent.VerifyWith` routes to that writes a row and then fails, when the
  judged action runs in a transaction and when it does not.
  """

  use AshAgent.DataCase, async: false

  alias AshAgent.Preparations.VerifyWith
  alias AshAgent.Test.CredentialCheck

  defmodule LowJudge do
    @moduledoc false
    @behaviour AshAgent.VerifyWith.Judge

    @impl true
    def verify(_criterion, _evidence, _opts),
      do: {:ok, %{"verdict" => "not_met", "reasons" => [], "cited" => []}}
  end

  defmodule Recorder do
    @moduledoc false
    @behaviour AshAgent.VerifyWith.Recorder

    @impl true
    def record(entry, _input), do: send(self(), {:recorded, entry})
  end

  defmodule Write do
    @moduledoc false
    def row!(who) do
      CredentialCheck
      |> Ash.Changeset.for_create(:record, %{
        licence_number: "#{who}-#{System.unique_integer([:positive])}"
      })
      |> Ash.create!(authorize?: false)
    end
  end

  defmodule Reply do
    @moduledoc false
    use Ash.Resource, domain: AshAgent.VerifyWithTransactionTest.Domain

    # What the review action does after it wrote its row.
    @ends [:ok, :error, :exit, :throw, :raise]

    actions do
      for transaction? <- [true, false], how <- @ends do
        action :"judged_#{if transaction?, do: "in", else: "without"}_#{how}", :string do
          transaction? transaction?
          touches_resources [CredentialCheck]

          run fn _input, _ctx ->
            Write.row!("judged")
            {:ok, "SYNTHETIC"}
          end

          prepare {VerifyWith,
                   question: "Answers it.",
                   on_low: {:route, :"review_#{how}"},
                   judge: LowJudge,
                   recorder: Recorder}
        end
      end

      for how <- @ends do
        action :"review_#{how}" do
          transaction? true
          touches_resources [CredentialCheck]
          argument :how, :atom, default: how

          run fn input, _ctx ->
            Write.row!("review")

            case input.arguments.how do
              :ok -> :ok
              :error -> {:error, "SYNTHETIC: refused"}
              :exit -> exit(:timeout)
              :throw -> throw(:stop)
              :raise -> raise "SYNTHETIC: broken"
            end
          end
        end
      end
    end
  end

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      resource AshAgent.VerifyWithTransactionTest.Reply
    end
  end

  defp run(action) do
    Reply |> Ash.ActionInput.for_action(action, %{}) |> Ash.run_action()
  catch
    kind, reason -> {kind, reason}
  end

  defp rows,
    do:
      CredentialCheck
      |> Ash.read!(authorize?: false)
      |> Enum.map(&hd(String.split(&1.licence_number, "-")))
      |> Enum.sort()

  test "a route that succeeds keeps both rows, in a transaction or not" do
    for action <- [:judged_in_ok, :judged_without_ok] do
      assert {:ok, "SYNTHETIC"} = run(action)
      assert_received {:recorded, %{"routed" => "ok"}}
    end

    assert rows() == ["judged", "judged", "review", "review"]
  end

  test "in a transaction a route that writes and then fails takes the judged action with it" do
    for {action, failed} <- [
          judged_in_error: :error,
          judged_in_exit: :exit,
          judged_in_throw: :throw,
          judged_in_raise: :error
        ] do
      assert {^failed, _reason} = run(action)
      assert rows() == [], "#{action} kept rows"
      refute_received {:recorded, _entry}
    end
  end

  test "without one its own rows are rolled back, the result is returned and the entry says so" do
    for {action, routed} <- [
          judged_without_error: "failed: Ash.Error.Unknown",
          judged_without_exit: "failed: exit, :timeout",
          judged_without_throw: "failed: throw, :stop",
          judged_without_raise: "failed: "
        ] do
      assert {:ok, "SYNTHETIC"} = run(action)
      assert_received {:recorded, %{"routed" => says}}
      assert String.starts_with?(says, routed)
    end

    assert rows() == List.duplicate("judged", 4)
  end
end
