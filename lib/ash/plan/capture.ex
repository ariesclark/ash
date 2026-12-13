# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Plan.Capture do
  @moduledoc false
  # Runs a read up to its data layer query and hands back everything it built, instead of running
  # it. `Ash.Plan` reads with this at build time; nothing here runs at request time.

  @doc false
  # Called by `Ash.Actions.Read` once the data layer query is built.
  def capture(opts, read) do
    case opts[:ash_plan_capture] do
      nil ->
        :ok

      %{} = _run when is_struct(read.count, Task) ->
        Task.shutdown(read.count, :brutal_kill)
        throw({__MODULE__, {:unsupported, :count}})

      # Hooks that run before the data layer query ran once, here; a planned read would skip them.
      %{run_query: query}
      when query.before_action != [] or query.around_transaction != [] or
             query.before_transaction != [] or query.after_transaction != [] ->
        throw({__MODULE__, {:unsupported, :hooks}})

      %{} = run ->
        throw({__MODULE__, Map.merge(run, Map.put(read, :opts, opts))})

      true ->
        throw({__MODULE__, {:unsupported, :no_run_state}})
    end
  end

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
    result =
      Ash.Actions.Read.run(
        query,
        query.action,
        Keyword.put(opts, :ash_plan_capture, true)
      )

    {:error, {:no_data_layer_query, result}}
  rescue
    error -> {:error, {:raised, error}}
  catch
    {__MODULE__, {:unsupported, reason}} -> {:error, reason}
    {__MODULE__, captured} -> {:ok, captured}
  end
end
