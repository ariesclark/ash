# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Policy.Check.Expression do
  @moduledoc "The check module used for `expr`s in policies"
  use Ash.Policy.FilterCheck

  @impl true
  def describe(opts) do
    inspect(opts[:expr])
  end

  @impl true
  def filter(_, authorizer, opts) do
    if Ash.Plan.Policy.building?() do
      Ash.Plan.Policy.lift_request_parts(opts[:expr], fn part ->
        Ash.Plan.Policy.fact_filter(__MODULE__, [expr: part], authorizer, :positive)
      end)
    else
      opts[:expr]
    end
  end

  @impl true
  def compile_dependencies(opts) do
    if reads_data?(opts[:expr]), do: {:filter, opts[:expr]}, else: :request
  end

  @doc false
  def reads_data?(%Ash.Query.Ref{}), do: true
  def reads_data?(%Ash.Query.Exists{}), do: true
  def reads_data?(%Ash.Query.Parent{}), do: true
  def reads_data?({:_ref, _, _}), do: true
  def reads_data?(%_{} = struct), do: struct |> Map.from_struct() |> reads_data?()
  def reads_data?(%{} = map), do: Enum.any?(map, fn {_, value} -> reads_data?(value) end)
  def reads_data?(list) when is_list(list), do: Enum.any?(list, &reads_data?/1)

  def reads_data?(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> reads_data?()

  def reads_data?(_), do: false

  @impl true
  def prefer_expanded_description?, do: true
end
