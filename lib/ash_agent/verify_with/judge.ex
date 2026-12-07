# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.VerifyWith.Judge do
  @moduledoc """
  The judge a verifier question is put to (`AshAgent.VerifyWith`).

  `verify/3` receives the criterion and the evidence and returns a verdict map with
  string keys: `"verdict"` (one of `AshAgent.VerifyWith.verdicts/0`) and optionally
  `"reasons"` (a list of strings) and `"cited"` (the ids of the evidence it cites).
  A verdict outside the vocabulary is read as `insufficient`; `{:error, reason}` and a
  raise are read as `insufficient` too, with the reason recorded.

    * `criterion`: `%{"id", "version", "question"}`.
    * `evidence`: `%{"result" => result, "request" => %{argument => value}, "resource", "action"}`.
    * `opts`: the action's `judge_opts`.

  The package's default is `AshAgent.VerifyWith.AcceptanceJudge`, which judges through
  `ash_acceptance`'s judged criteria when that package is loaded.
  """

  @callback verify(criterion :: map(), evidence :: map(), opts :: keyword()) ::
              {:ok, map()} | {:error, term()}
end
