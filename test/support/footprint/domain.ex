# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Test.Footprint.Domain do
  @moduledoc "The domain of the footprint test resources, which keep their rows in ETS."
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource AshAgent.Test.Footprint.Audit
    resource AshAgent.Test.Footprint.Line
    resource AshAgent.Test.Footprint.Order
  end
end
