# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Actions.Read.Plan do
  @moduledoc false
  # A read as `Ash.Actions.Read.plan/3` decided it, for `Ash.Actions.Read.run_plan/1` to run.

  @enforce_keys [
    :query,
    :initial_query,
    :opts,
    :calculations_at_runtime,
    :calculations_in_query,
    :source_fields,
    :missing_pkeys?,
    :authorized
  ]
  defstruct @enforce_keys
end
