# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.VerifyWithTest do
  use ExUnit.Case, async: true

  alias AshAgent.Preparations.VerifyWith

  defmodule FakeJudge do
    @moduledoc false
    @behaviour AshAgent.VerifyWith.Judge

    @impl true
    def verify(criterion, evidence, opts) do
      send(self(), {:judged, criterion, evidence})

      case opts[:answer] do
        :raise -> raise "judge down"
        :error -> {:error, :timeout}
        verdict -> {:ok, %{"verdict" => verdict, "reasons" => ["fake"], "cited" => ["a1"]}}
      end
    end
  end

  defmodule Recorder do
    @moduledoc false
    @behaviour AshAgent.VerifyWith.Recorder

    @impl true
    def record(entry, _input), do: send(self(), {:recorded, entry})
  end

  defmodule Reply do
    @moduledoc false
    use Ash.Resource, domain: AshAgent.VerifyWithTest.Domain

    actions do
      action :compose, :map do
        argument :request, :string, allow_nil?: false
        argument :answer, :term

        run fn input, _ctx -> {:ok, %{text: "re: " <> input.arguments.request}} end

        prepare {VerifyWith,
                 question: "The result answers the request.",
                 against: [:request],
                 judge: FakeJudge,
                 judge_opts: [answer: "met"],
                 recorder: Recorder}
      end

      action :flagged, :map do
        argument :request, :string, allow_nil?: false
        run fn input, _ctx -> {:ok, %{text: input.arguments.request}} end

        prepare {VerifyWith,
                 question: "Answers it.",
                 against: [:request],
                 on_low: :flag,
                 judge: FakeJudge,
                 judge_opts: [answer: "not_met"]}
      end

      action :unknown, :string do
        run fn _input, _ctx -> {:ok, "plain"} end

        prepare {VerifyWith,
                 question: "Answers it.",
                 on_low: :flag,
                 judge: FakeJudge,
                 judge_opts: [answer: "pass"],
                 recorder: Recorder}
      end

      action :raising, :string do
        run fn _input, _ctx -> {:ok, "still returned"} end

        prepare {VerifyWith,
                 question: "Answers it.",
                 judge: FakeJudge,
                 judge_opts: [answer: :raise],
                 recorder: Recorder}
      end

      action :failing_judge, :string do
        run fn _input, _ctx -> {:ok, "x"} end

        prepare {VerifyWith,
                 question: "Answers it.",
                 judge: FakeJudge,
                 judge_opts: [answer: :error],
                 recorder: Recorder}
      end

      action :routed, :map do
        argument :request, :string, allow_nil?: false
        run fn input, _ctx -> {:ok, %{text: input.arguments.request}} end

        prepare {VerifyWith,
                 id: "reply.answers",
                 version: 2,
                 question: "Answers it.",
                 against: [:request],
                 on_low: {:route, :review},
                 judge: FakeJudge,
                 judge_opts: [answer: "review"],
                 recorder: Recorder}
      end

      action :review do
        argument :verification, :map
        argument :subject, :term

        run fn input, _ctx ->
          send(self(), {:review, input.arguments.verification, input.arguments.subject})
          :ok
        end
      end

      action :default_judge, :string do
        run fn _input, _ctx -> {:ok, "x"} end
        prepare {VerifyWith, question: "Answers it.", recorder: Recorder}
      end
    end
  end

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      resource AshAgent.VerifyWithTest.Reply
    end
  end

  defp run(action, args \\ %{}, opts \\ []) do
    Reply
    |> Ash.ActionInput.for_action(action, args, opts)
    |> Ash.run_action()
  end

  test "a met verdict returns the result unchanged and records the entry" do
    assert {:ok, %{text: "re: refund?"}} = run(:compose, %{request: "refund?"})

    assert_received {:judged, %{"id" => id, "version" => 1, "question" => q},
                     %{"request" => %{"request" => "refund?"}, "result" => %{text: "re: refund?"}}}

    assert id == "AshAgent.VerifyWithTest.Reply.compose.verify"
    assert q == "The result answers the request."

    assert_received {:recorded, entry}
    assert %{"verdict" => "met", "low" => false, "cited" => ["a1"], "action" => "compose"} = entry
    assert entry["lineage"] == nil
  end

  test "the entry fingerprints the request and the result it judged" do
    assert {:ok, _} = run(:compose, %{request: "refund?"})
    assert_received {:recorded, %{"subject" => %{"request" => request, "result" => result}}}
    assert request =~ ~r/^[0-9a-f]{64}$/
    assert result =~ ~r/^[0-9a-f]{64}$/

    assert {:ok, _} = run(:compose, %{request: "another?"})
    assert_received {:recorded, %{"subject" => %{"request" => other}}}
    refute other == request
  end

  test "telemetry carries the entry" do
    ref = make_ref()
    pid = self()

    :telemetry.attach(
      "verify-with-#{inspect(ref)}",
      [:ash_agent, :verify_with, :verdict],
      fn _event, %{duration: d}, meta, _ -> send(pid, {:telemetry, d, meta}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("verify-with-#{inspect(ref)}") end)
    run(:compose, %{request: "a"})

    assert_received {:telemetry, d, %{entry: %{"verdict" => "met"}, action: :compose}}
    assert is_integer(d)
  end

  test ":flag attaches a low entry to a map result" do
    assert {:ok, %{text: "x", verification: v}} = run(:flagged, %{request: "x"})
    assert %{"verdict" => "not_met", "low" => true, "flagged" => true} = v
  end

  test "an unknown verdict is insufficient, never a pass, and a non-map result is left alone" do
    assert {:ok, "plain"} = run(:unknown)
    assert_received {:recorded, entry}
    assert %{"verdict" => "insufficient", "low" => true} = entry
    assert [reason] = entry["reasons"]
    assert reason =~ "unknown verdict"
    assert entry["flagged"] =~ "not a map"
  end

  test "a raising judge never fails the action" do
    assert {:ok, "still returned"} = run(:raising)
    assert_received {:recorded, %{"verdict" => "insufficient", "reasons" => [reason]}}
    assert reason =~ "judge down"
  end

  test "a judge error is insufficient with its reason" do
    assert {:ok, "x"} = run(:failing_judge)
    assert_received {:recorded, %{"verdict" => "insufficient", "reasons" => [reason]}}
    assert reason =~ ":timeout"
  end

  test "{:route, action} hands a low verdict to the review action and returns the result" do
    assert {:ok, %{text: "q"}} = run(:routed, %{request: "q"})

    assert_received {:review, %{"id" => "reply.answers", "version" => 2, "verdict" => "review"},
                     %{text: "q"}}

    assert_received {:recorded, %{"routed" => "ok"}}
  end

  test "the entry names the agent run that called the action" do
    context = %{ash_agent: %{invocation_id: "inv-1", invocation_key: "run:r1:4:call_7"}}
    assert {:ok, _} = run(:compose, %{request: "a"}, context: context)

    assert_received {:recorded,
                     %{
                       "lineage" => %{
                         run_id: "r1",
                         step_id: "4",
                         tool_call_id: "call_7",
                         invocation_id: "inv-1"
                       }
                     }}
  end

  test "the default judge is insufficient when ash_acceptance is not loaded" do
    refute Code.ensure_loaded?(AshAcceptance.AgentRun.Judged)
    assert {:ok, "x"} = run(:default_judge)
    assert_received {:recorded, %{"verdict" => "insufficient", "reasons" => [reason]}}
    assert reason =~ "ash_acceptance is not loaded"
  end

  test "init refuses an unknown on_low and a missing question" do
    assert {:error, message} = VerifyWith.init(question: "q", on_low: :block)
    assert message =~ "on_low"
    assert {:error, _} = VerifyWith.init(on_low: :record)
    assert {:ok, opts} = VerifyWith.init(question: "q")
    assert opts[:on_low] == :record
  end
end
