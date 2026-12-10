# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Actions.Read.LoadStrategy.Inline do
  @moduledoc false
  # Loads relationships inline with the parent's data layer query, then post-processes their rows
  # as a separate read would.
  #
  # Related reads are built, preparations included, once the parent's before action hooks have
  # run, just before its data layer query is built. Anything that must happen around running a
  # read (before action and transaction hooks, a transaction, a lock) makes it load separately,
  # with the query already prepared.

  alias Ash.Actions.Read.Relationships

  @key :__ash_relationship_loads__

  # Builds the related reads of `load` that the data layer can select, returning them for
  # `Ash.DataLayer.add_relationship_loads/3`. Which loads it selects (`inline`) and which load
  # separately (`separate`) go in the query's private context; `query.load` stays as it is, for a
  # rerun such as `Ash.page/2`.
  def split(query, load, opts) do
    if load_strategy(query) == :inline && can_inline_loads?(query, load, opts) do
      {inline, separate} =
        load
        |> Enum.map(fn {name, related_query} -> build(query, name, related_query) end)
        |> Enum.split_with(&match?({:inline, _}, &1))

      inline = Enum.map(inline, fn {:inline, entry} -> entry end)
      separate = Enum.map(separate, fn {:separate, name_and_query} -> name_and_query end)

      query =
        Ash.Query.set_context(query, %{
          private: %{inline_loads: %{inline: inline, separate: separate}}
        })

      {query, Enum.map(inline, &{&1.name, &1.relationship, &1.data_layer_query})}
    else
      {query, []}
    end
  end

  # Attaches the loads `query_ran` selected and returns `query` with the loads still to run
  # separately.
  def attach(records, query, query_ran) do
    case query_ran.context[:private][:inline_loads] do
      nil ->
        {:ok, records, query}

      # No records: as a separate read's after action hooks don't run without parent rows, an
      # inline read's mustn't either.
      %{separate: separate} when records == [] ->
        {:ok, records, %{query | load: separate}}

      %{inline: inline, separate: separate} ->
        # A load missing from any record (an after action hook replaced it, or the data layer
        # left it out) loads separately.
        {returned, missing} =
          Enum.split_with(inline, fn entry ->
            Enum.all?(records, &Map.has_key?(&1.__metadata__[@key] || %{}, entry.name))
          end)

        with {:ok, records} <- attach_inline(records, returned) do
          missing = Enum.map(missing, &{&1.name, &1.related_query})
          {:ok, records, %{query | load: separate ++ missing}}
        end
    end
  end

  defp attach_inline(records, entries) do
    entries
    |> Enum.map(&{&1.relationship, &1.related_query, related_records(&1, records)})
    |> Relationships.attach_related_records(records)
    |> case do
      {:ok, records} ->
        {:ok,
         Enum.map(records, fn record ->
           %{record | __metadata__: Map.delete(record.__metadata__, @key)}
         end)}

      error ->
        error
    end
  end

  defp related_records(entry, records) do
    pkey = Ash.Resource.Info.primary_key(entry.relationship.destination)

    records
    |> Enum.flat_map(&Map.fetch!(&1.__metadata__[@key], entry.name))
    |> Enum.uniq_by(&Map.take(&1, pkey))
    |> entry.records_from_rows.()
  end

  # The read's `load_strategy` option, which its related reads inherit, or else the data layer's
  # default.
  defp load_strategy(query) do
    query.context[:shared][:private][:load_strategy] ||
      Ash.DataLayer.default_load_strategy(query.resource)
  end

  # The caller of `Ash.data_layer_query/2` may run or wrap the query itself, so only related reads
  # built here select loads.
  defp can_inline_loads?(query, load, opts) do
    load not in [[], nil] && !opts[:initial_data] && !opts[:lazy?] &&
      (!opts[:data_layer_query?] || opts[:inline_load?]) &&
      plain_data_layer_query?(query) && !query.context[:data_layer][:lateral_join_source]
  end

  # Whether the data layer query Ash builds for `query` is the one that runs: `modify_query` may
  # wrap it after loads are selected, `distinct` and combinations select from a subquery, and a
  # manual action, or a result set with `Ash.Query.set_result/2`, runs no data layer query.
  defp plain_data_layer_query?(query) do
    is_nil(query.action.manual) && is_nil(query.action.modify_query) &&
      query.combination_of == [] && query.distinct in [nil, []] &&
      !Map.has_key?(query.context[:private] || %{}, :action_result)
  end

  defp build(query, name, related_query) do
    relationship = Ash.Resource.Info.relationship(query.resource, name)

    # Checked before preparing as well as after, so a load that can't be inlined isn't prepared
    # for nothing.
    if inlinable_before_prepare?(query, relationship, related_query) do
      {_, prepared} = Relationships.related_query(name, [], related_query, query)

      # A related read that can't be inlined, or fails to build, loads separately, which reports
      # its error with the relationship's path. The separate load builds its related query again
      # from this one, adding the relationship's filter and sort a second time, which doesn't
      # change its rows. Preparations don't run again on a query that already ran them.
      with true <- prepared.valid? && inlinable_after_prepare?(prepared),
           {:ok, entry} <- build_entry(name, relationship, prepared, query) do
        {:inline, entry}
      else
        false -> {:separate, {name, without_lateral_join(prepared)}}
        {:error, _} -> {:separate, {name, without_lateral_join(prepared)}}
      end
    else
      {:separate, {name, related_query}}
    end
  end

  # The separate read decides its own lateral join, from the records it loads for.
  defp without_lateral_join(query) do
    %{
      query
      | context:
          Map.update(query.context, :data_layer, %{}, &Map.delete(&1, :lateral_join_source))
    }
  end

  defp inlinable_before_prepare?(query, relationship, related_query) do
    relationship.type != :many_to_many && relationship.authorize_read_with in [nil, :filter] &&
      !Map.get(relationship, :no_attributes?) &&
      Ash.Resource.Info.primary_key(relationship.destination) != [] &&
      fits_in_parent_query?(related_query) &&
      Ash.DataLayer.data_layer_can?(query.resource, {:load_strategy, :inline, relationship})
  end

  # Checked again once prepared, since preparations can add any of these, and
  # `Relationships.related_query/4` adds the relationship's limit and offset.
  defp inlinable_after_prepare?(related_query) do
    fits_in_parent_query?(related_query) && plain_data_layer_query?(related_query) &&
      !related_query.action.transaction? &&
      !related_query.context[:data_layer][:lateral_join_source] &&
      !Ash.Filter.has_parent_expr?(related_query.filter) &&
      !Enum.any?(related_query.sort || [], fn {sort, _} -> Ash.Filter.has_parent_expr?(sort) end)
  end

  defp fits_in_parent_query?(related_query) do
    !related_query.context[:private][:lazy?] && is_nil(related_query.limit) &&
      related_query.offset in [nil, 0] && is_nil(related_query.page) &&
      is_nil(related_query.lock) && related_query.before_action == [] &&
      related_query.before_transaction == [] && related_query.after_transaction == [] &&
      related_query.around_transaction == []
  end

  defp build_entry(name, relationship, related_query, query) do
    related_query =
      related_query
      |> Relationships.select_destination_attribute(relationship)
      |> Ash.Query.set_context(%{
        parent_stack: [query.resource | Ash.Actions.Read.parent_stack_from_context(query.context)]
      })

    with {:ok, %{query: data_layer_query, records_from_rows: records_from_rows}} <-
           Ash.Actions.Read.unpaginated_read(related_query, nil,
             data_layer_query?: true,
             inline_load?: true,
             authorize_with: relationship.authorize_read_with
           ) do
      {:ok,
       %{
         name: name,
         relationship: relationship,
         related_query: related_query,
         data_layer_query: data_layer_query,
         records_from_rows: records_from_rows
       }}
    end
  end
end
