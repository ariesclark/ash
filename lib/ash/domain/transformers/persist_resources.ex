# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Domain.Transformers.PersistResources do
  @moduledoc false
  use Spark.Dsl.Transformer

  def transform(dsl_state) do
    resources =
      dsl_state
      |> Spark.Dsl.Transformer.get_entities([:resources])
      |> Enum.map(& &1.resource)

    {:ok, Spark.Dsl.Transformer.persist(dsl_state, :resources, resources)}
  end
end
