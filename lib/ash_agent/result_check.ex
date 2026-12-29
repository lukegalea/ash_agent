# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.ResultCheck do
  @moduledoc """
  A deterministic check of a tool result, run before an agent run's model reads it.

  Name it in the effects declaration of the action the tool runs
  (`result_checks: [MyApp.NoCardNumbers, {MyApp.FitsSchema, schema: "..."}]`). Every
  result of that action is checked, whether the action runs inside the tool loop or as a
  governed invocation (`AshAgent.Run.ToolResult`), and as a tool program's step when the host
  names the action (`AshAgent.Program.Types`). A check is also how an action declares that an
  answer means failure: one that rejects `%{"ok" => false}` keeps it from being read as a result.

  `check/3` receives:

    * `result`: the result as the model would read it, decoded from its JSON text (a
      map, a list, or the text itself when it is not JSON);
    * `call`: `%{tool: name, target: "Resource.action", input: map}`, the call's inputs;
    * `opts`: the options the declaration gives it, `[]` for a bare module.

  It answers `:ok` to pass the result, or `{:reject, reason}` with `reason` a string to
  withhold it: the model reads that the result was withheld, by which check and why, and
  never the result. A check that raises, or answers anything else, withholds the result
  too: a check that cannot rule does not let a result through.
  """

  @callback check(result :: term(), call :: map(), opts :: keyword()) ::
              :ok | {:reject, String.t()}
end
