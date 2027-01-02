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
        answer when is_function(answer, 0) -> answer.()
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

      action :routed_nowhere, :map do
        argument :request, :string, allow_nil?: false
        run fn input, _ctx -> {:ok, %{text: input.arguments.request}} end

        prepare {VerifyWith,
                 question: "Answers it.",
                 on_low: {:route, :broken_review},
                 judge: FakeJudge,
                 judge_opts: [answer: "review"],
                 recorder: Recorder}
      end

      for {name, broken} <- [
            routed_to_exit: :exiting_review,
            routed_to_throw: :throwing_review
          ] do
        action name, :map do
          argument :request, :string, allow_nil?: false
          run fn input, _ctx -> {:ok, %{text: input.arguments.request}} end

          prepare {VerifyWith,
                   question: "Answers it.",
                   on_low: {:route, broken},
                   judge: FakeJudge,
                   judge_opts: [answer: "review"],
                   recorder: Recorder}
        end
      end

      action :exiting_review do
        argument :subject, :term

        run fn input, _ctx ->
          exit({:timeout, {GenServer, :call, [input.arguments.subject]}})
        end
      end

      action :throwing_review do
        argument :subject, :term
        run fn input, _ctx -> throw(input.arguments.subject) end
      end

      action :broken_review do
        argument :subject, :term
        run fn input, _ctx -> raise "cannot review #{inspect(input.arguments.subject)}" end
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
    assert reason == "the judge raised: RuntimeError"
  end

  test "of what a judge raises, exits with or returns unread, only a name is recorded" do
    evidence = %{"result" => "card 4111", "request" => %{}}

    for {answer, reason} <- [
          {fn -> raise ArgumentError, "bad: card 4111" end, "the judge raised: ArgumentError"},
          {fn -> :erlang.error({:badkey, "card 4111"}) end, "the judge raised: KeyError"},
          {fn -> throw("card 4111") end, "the judge exited: throw, a reason that is not text"},
          {fn -> exit({:timeout, {GenServer, :call, ["card 4111"]}}) end,
           "the judge exited: exit, :timeout"},
          {fn -> {:ok, %{"verdict" => "card 4111"}} end, "the judge returned an unknown verdict"},
          {fn -> {:ok, "card 4111"} end, "the judge returned no verdict"},
          {fn -> "card 4111" end,
           "the judge returned neither {:ok, verdict} nor {:error, reason}"},
          {fn -> {:error, {:unreadable, "card 4111"}} end, "the judge failed: :unreadable"},
          {fn -> {:error, Ash.Error.to_error_class(RuntimeError.exception("card 4111"))} end,
           "the judge failed: Ash.Error.Unknown"},
          {fn -> {:error, %{answer: "card 4111"}} end,
           "the judge failed: a reason that is not text"}
        ] do
      entry = AshAgent.VerifyWith.judge(FakeJudge, %{}, evidence, answer: answer)
      assert %{"verdict" => "insufficient", "low" => true, "reasons" => [^reason]} = entry
    end
  end

  test "a reason the judge returns as a text or an exception is recorded as it gives it" do
    for error <- ["the endpoint is down", RuntimeError.exception("the endpoint is down")] do
      entry = AshAgent.VerifyWith.judge(FakeJudge, %{}, %{}, answer: fn -> {:error, error} end)
      assert entry["reasons"] == ["the judge failed: the endpoint is down"]
    end
  end

  test "a recorder that fails is logged by name, without the entry" do
    defmodule FailingRecorder do
      @moduledoc false
      @behaviour AshAgent.VerifyWith.Recorder

      @impl true
      def record(%{"how" => "raise"} = entry, _source), do: raise("no room for #{inspect(entry)}")
      def record(entry, _source), do: exit({:noproc, entry})
    end

    for {how, line} <- [{"raise", "raised: RuntimeError"}, {"exit", "exited: exit, :noproc"}] do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          entry = %{"how" => how, "reasons" => ["card 4111"]}
          assert :ok = AshAgent.VerifyWith.record(FailingRecorder, entry, nil)
        end)

      assert log =~ "the recorder #{line}"
      refute log =~ "4111"
    end
  end

  test "a route that fails is recorded by the error's type" do
    args = %{request: "card 4111"}
    assert {:ok, %{text: "card 4111"}} = run(:routed_nowhere, args)
    assert_received {:recorded, %{"routed" => "failed: " <> type}}
    assert type in ["RuntimeError", "Ash.Error.Unknown"]
  end

  test "a route that exits or throws is recorded by its type, and the result is returned" do
    for {action, routed} <- [
          routed_to_exit: "failed: exit, :timeout",
          routed_to_throw: "failed: throw, a reason that is not text"
        ] do
      assert {:ok, %{text: "card 4111"}} = run(action, %{request: "card 4111"})
      assert_received {:recorded, %{"verdict" => "review", "low" => true, "routed" => ^routed}}
    end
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
