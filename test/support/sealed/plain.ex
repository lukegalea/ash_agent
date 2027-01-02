# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Sealed.Plain do
  @moduledoc "The triggers of a host that encrypts nothing."
  use Ash.Resource,
    domain: AshAgent.Test.Domain,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshOban],
    fragments: [AshAgent.Invocation]

  postgres do
    table "invocations"
    migrate? false
    repo AshAgent.Test.Repo
  end

  invocation do
    execution_identity(AshAgent.Test.ExecutionIdentity)
    digest_key(AshAgent.Test.DigestKey)
    authority(AshAgent.Test.Authority)
  end

  oban do
    triggers do
      trigger :execute do
        action :execute
        scheduler_cron false
        queue :sealed
        worker_module_name __MODULE__.ExecuteWorker
      end

      trigger :reconcile do
        action :reconcile
        scheduler_cron false
        queue :sealed
        worker_module_name __MODULE__.ReconcileWorker
      end

      trigger :request_cancel do
        action :request_cancel
        scheduler_cron false
        queue :sealed
        worker_module_name __MODULE__.CancelWorker
      end
    end
  end
end
