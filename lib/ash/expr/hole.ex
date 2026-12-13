# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Expr.Hole do
  @moduledoc false
  # An input of an expression that isn't known until a request: a field of the actor, an
  # argument, or a value from the context. `Ash.Expr.fill_template/2` given `holes: true` puts
  # one where a template asks for an input, so the expression can be hydrated, and its
  # statement built, once for every request.
  #
  # `input` names it: `{:actor, path}`, `{:arg, name}` or `{:context, path}`.

  @enforce_keys [:input]
  defstruct [:input]

  @type t :: %__MODULE__{
          input: {:actor, [atom]} | {:arg, atom} | {:context, [atom]}
        }
end
