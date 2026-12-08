# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Actions.Read.LoadStrategy do
  @moduledoc false
  # How a read's relationships load. `:separate`, the default, runs one query per relationship
  # after the parent's. With `:subquery` (`config :ash, :default_load_strategy, :subquery`), the
  # data layer runs the loads it can as subqueries of the parent's query, so a read with loads is
  # one round trip. Each related read is prepared, authorized and built exactly as it would
  # be to run on its own (`data_layer_query?: true`); only running it is left to the parent's
  # query. Its rows then go through the same post-processing (authorizing results, after action
  # hooks, runtime calculations, its own loads, field policies) and are attached as usual.

  alias Ash.Actions.Read.Relationships

  @key :__ash_subquery_loads__

  defstruct [:name, :load, :relationship, :related_query, :data_layer_query, :process]

  @doc "Splits off the loads the data layer runs as subqueries of `query`."
  def split(query, opts) do
    if Application.get_env(:ash, :default_load_strategy, :separate) == :subquery &&
         subquery_parent?(query, opts) do
      {subquery, separate} =
        Enum.reduce(query.load, {[], []}, fn {name, related_query} = load, {subquery, separate} ->
          case build(query, name, related_query) do
            {:ok, entry} -> {[%{entry | load: load} | subquery], separate}
            :error -> {subquery, [load | separate]}
          end
        end)

      {%{query | load: Enum.reverse(separate)}, Enum.reverse(subquery)}
    else
      {query, []}
    end
  end

  @doc "`query` without the loads in `entries`."
  def without(query, []), do: query

  def without(query, entries),
    do: %{query | load: Keyword.drop(query.load, Enum.map(entries, & &1.name))}

  def data_layer_entries(entries) do
    Enum.map(entries, &{&1.name, &1.relationship, &1.data_layer_query})
  end

  @doc """
  Runs the related reads' post-processing on the rows the data layer returned, and attaches
  them. A load the data layer didn't take is loaded on its own, as it would have been.
  """
  def attach(records, [], _query, _opts), do: {:ok, records}
  def attach([], _entries, _query, _opts), do: {:ok, []}

  def attach([first | _] = records, entries, query, opts) do
    {taken, declined} =
      Enum.split_with(entries, &Map.has_key?(first.__metadata__[@key] || %{}, &1.name))

    with {:ok, records} <- attach_taken(records, taken) do
      case declined do
        [] ->
          {:ok, records}

        declined ->
          Relationships.load(
            records,
            %{query | load: Enum.map(declined, & &1.load)},
            false,
            !!opts[:reuse_values?]
          )
      end
    end
  end

  defp attach_taken(records, []), do: {:ok, records}

  defp attach_taken(records, entries) do
    entries
    |> Enum.reduce_while({:ok, records}, fn entry, {:ok, records} ->
      pkey = Ash.Resource.Info.primary_key(entry.relationship.destination)

      related =
        records
        |> Enum.flat_map(&Map.get(&1.__metadata__[@key] || %{}, entry.name, []))
        |> then(fn related ->
          if pkey == [], do: related, else: Enum.uniq_by(related, &Map.take(&1, pkey))
        end)

      case entry.process.(related) do
        {:ok, related} ->
          {:cont,
           {:ok,
            Relationships.attach_related(
              records,
              entry.relationship,
              related,
              entry.related_query
            )}}

        {:error, %Ash.Error.Forbidden{}} when entry.relationship.allow_forbidden_field? ->
          {:cont,
           {:ok,
            Enum.map(records, fn record ->
              Map.put(record, entry.name, %Ash.ForbiddenField{
                type: :relationship,
                field: entry.name
              })
            end)}}

        {:error, error} ->
          {:halt, {:error, Ash.Error.set_path(error, entry.name)}}
      end
    end)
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

  # A data layer query asked for through `Ash.data_layer_query/2` is the caller's to run or
  # compose (in a subquery, say), so only the related queries built here add their own loads.
  defp subquery_parent?(query, opts) do
    query.load not in [[], nil] && !opts[:initial_data] && !opts[:lazy?] &&
      (!opts[:data_layer_query?] || opts[:subquery_load?]) &&
      is_nil(query.action.manual) && query.combination_of == [] &&
      !query.context[:data_layer][:lateral_join_source] &&
      function_exported?(Ash.DataLayer.data_layer(query.resource), :add_subquery_loads, 3)
  end

  defp build(query, name, related_query) do
    relationship = Ash.Resource.Info.relationship(query.resource, name)

    with %{} <- relationship,
         true <- !(match?(%Ash.Query{}, related_query) && related_query.context[:private][:lazy?]),
         true <- relationship.authorize_read_with in [nil, :filter],
         true <-
           Ash.DataLayer.data_layer_can?(
             query.resource,
             {:load_strategy, :subquery, relationship}
           ),
         {_, %Ash.Query{valid?: true} = related_query} <-
           Relationships.related_query(name, [], related_query, query),
         true <- subquery_related?(related_query),
         related_query <-
           related_query
           |> Relationships.select_destination_attribute(relationship)
           |> Ash.Query.set_context(%{
             accessing_from: %{source: relationship.source, name: relationship.name},
             parent_stack: [
               query.resource | Ash.Actions.Read.parent_stack_from_context(query.context)
             ]
           }),
         {:ok, %{query: data_layer_query, process: process}} <-
           Ash.Actions.Read.unpaginated_read(related_query, nil,
             data_layer_query?: true,
             subquery_load?: true,
             authorize_with: relationship.authorize_read_with
           ) do
      {:ok,
       %__MODULE__{
         name: name,
         relationship: relationship,
         related_query: related_query,
         data_layer_query: data_layer_query,
         process: process
       }}
    else
      _ -> :error
    end
  end

  defp subquery_related?(related_query) do
    is_nil(related_query.limit) && related_query.offset in [nil, 0] &&
      related_query.distinct in [nil, []] && is_nil(related_query.page) &&
      related_query.combination_of == [] && is_nil(related_query.action.manual) &&
      !related_query.context[:data_layer][:lateral_join_source] &&
      !Ash.Filter.has_parent_expr?(related_query.filter) &&
      !Enum.any?(related_query.sort || [], fn {sort, _} -> Ash.Filter.has_parent_expr?(sort) end)
  end
end
