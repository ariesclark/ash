# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Plan.Capture do
  @moduledoc false
  # Plans a read up to its data layer query and hands back everything it built, instead of running
  # it. `Ash.Plan` builds with this; nothing here runs at request time.

  @doc false
  # Runs `fun`, which prepares a query, as a build does: `{:ok, query}`, or `:error` when it
  # raises or the query has errors.
  def prepared(fun) do
    {query, _seen} = Ash.Plan.Policy.building(fun)
    if query.valid?, do: {:ok, query}, else: :error
  rescue
    _ -> :error
  end

  @doc false
  # Builds `query` with `opts` as far as its data layer query: `{:ok, captured}` or
  # `{:error, reason}`.
  def build(query, opts) do
    Ash.Actions.Read.capture(query, query.action, opts)
  rescue
    error -> {:error, {:raised, error}}
  end
end
