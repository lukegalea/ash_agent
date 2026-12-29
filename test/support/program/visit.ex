# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Program.VisitId do
  @moduledoc "The id of a visit."
  use Ash.Type.NewType, subtype_of: :string, constraints: [match: "^v[0-9]+$"]
end

defmodule AshAgent.Test.Program.OpenVisitId do
  @moduledoc "The id of a visit that is open."
  use Ash.Type.NewType, subtype_of: AshAgent.Test.Program.VisitId
end

defmodule AshAgent.Test.Program.PatientId do
  @moduledoc "The id of a patient, which is no visit's."
  use Ash.Type.NewType, subtype_of: :string
end

defmodule AshAgent.Test.Program.Referral do
  @moduledoc "A referral, which names the one it came from: a type that holds itself."
  use Ash.Type.NewType,
    subtype_of: :map,
    lazy_init?: true,
    constraints: [fields: [ward: [type: :string, allow_nil?: false], from: [type: __MODULE__]]]
end

defmodule AshAgent.Test.Program.Closed do
  @moduledoc "Refuses an answer that says the visit was not closed, whatever else it holds."
  @behaviour AshAgent.ResultCheck

  @impl true
  def check(%{"ok" => true}, _call, _opts), do: :ok
  def check(%{"ok" => false}, _call, _opts), do: {:reject, "the register did not close it"}
  def check(%{"raise" => true}, _call, _opts), do: raise("SYNTHETIC-SECRET")
  def check(_answer, _call, _opts), do: :no_ruling
end

defmodule AshAgent.Test.Program.Visits do
  @moduledoc """
  The actions behind the tools of `AshAgent.Program.TypesTest`: only what they declare is
  read. The test's host answers for them.
  """
  use Ash.Resource, domain: AshAgent.Test.Domain, extensions: [AshAgent.Effects]

  alias AshAgent.Test.Program.{Closed, OpenVisitId, PatientId, VisitId}

  effects do
    action :look_up, kind: :fetch, destructive?: false, idempotent?: true, result_checks: [Closed]
    action :look_up_text, kind: :fetch, destructive?: false, result_checks: [Closed]
    action :close, kind: :execute, destructive?: false, result_checks: [Closed]
  end

  resource do
    require_primary_key? false
  end

  actions do
    action :list, :map do
      constraints fields: [
                    ids: [type: {:array, VisitId}, allow_nil?: false],
                    open: [type: {:array, OpenVisitId}],
                    patient: [type: PatientId],
                    count: [type: :integer, allow_nil?: false],
                    share: [type: :float],
                    note: [type: :string],
                    seen_on: [type: :date]
                  ]

      run fn _input, _context -> {:error, "not run"} end
    end

    action :read_visit, :string do
      argument :id, VisitId, allow_nil?: false
      run fn _input, _context -> {:error, "not run"} end
    end

    action :read_many, {:array, :integer} do
      constraints items: [min: 0]
      argument :ids, {:array, VisitId}, allow_nil?: false
      run fn _input, _context -> {:error, "not run"} end
    end

    action :wait, :boolean do
      argument :minutes, :integer
      argument :hours, :decimal
      argument :until, :date
      argument :token, :uuid

      argument :page, :map,
        constraints: [fields: [count: [type: :integer, allow_nil?: false], note: [type: :string]]]

      run fn _input, _context -> {:error, "not run"} end
    end

    action :maybe, :string do
      allow_nil? true
      run fn _input, _context -> {:error, "not run"} end
    end

    action :refer, AshAgent.Test.Program.Referral do
      run fn _input, _context -> {:error, "not run"} end
    end

    action :nothing do
      run fn _input, _context -> {:error, "not run"} end
    end

    action :look_up, :map do
      run fn _input, _context -> {:error, "not run"} end
    end

    action :look_up_text, :string do
      run fn _input, _context -> {:error, "not run"} end
    end

    action :close, :map do
      run fn _input, _context -> {:error, "not run"} end
    end
  end
end
