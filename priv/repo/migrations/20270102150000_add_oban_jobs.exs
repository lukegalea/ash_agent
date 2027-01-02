# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Repo.Migrations.AddObanJobs do
  @moduledoc "The job table of the test host whose triggers run (`AshAgent.SealedJobsTest`)."

  use Ecto.Migration

  def up, do: Oban.Migration.up()
  def down, do: Oban.Migration.down(version: 1)
end
