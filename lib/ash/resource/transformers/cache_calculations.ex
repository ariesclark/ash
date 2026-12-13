# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Resource.Transformers.CacheCalculations do
  @moduledoc """
  Persists commonly used calculation information.
  """
  use Spark.Dsl.Transformer

  alias Spark.Dsl.Transformer

  def after?(_), do: true

  def transform(dsl_state) do
    expressions = Ash.Resource.Expressions.module(Transformer.get_persisted(dsl_state, :module))

    dsl_state =
      dsl_state
      |> Ash.Resource.Info.calculations()
      |> Enum.reduce(dsl_state, fn
        %{calculation: {Ash.Resource.Calculation.Expression, opts}} = calc, dsl_state ->
          calc = %{
            calc
            | calculation:
                {Ash.Resource.Calculation.Expression,
                 Keyword.put(opts, :resolved, {expressions, calc.name})}
          }

          Transformer.replace_entity(dsl_state, [:calculations], calc, &(&1.name == calc.name))

        _calc, dsl_state ->
          dsl_state
      end)

    calculations =
      Ash.Resource.Info.calculations(dsl_state)

    calculations_by_name =
      calculations
      |> Enum.reduce(%{}, fn %{name: name} = calc, acc ->
        acc
        |> Map.put(name, calc)
        # String keys point at the name rather than holding a second copy of the struct,
        # which would otherwise be embedded twice in the compiled module.
        |> Map.put(to_string(name), name)
      end)

    calculation_names = Enum.map(calculations, & &1.name)

    {:ok,
     persist(
       dsl_state,
       %{
         calculation_names: calculation_names,
         calculations_by_name: calculations_by_name
       }
     )}
  end

  defp persist(dsl, map) do
    Enum.reduce(map, dsl, fn {key, value}, dsl ->
      Transformer.persist(dsl, key, value)
    end)
  end
end
