# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Test.Actions.Read.LoadStrategyTest do
  @moduledoc false
  use ExUnit.Case, async: false

  defmodule DataLayer do
    @moduledoc false
    # `Ash.DataLayer.Simple`, claiming every inline load and reporting the ones it is given. Its
    # default load strategy is the test process's.
    use Spark.Dsl.Extension, transformers: [], sections: []

    @behaviour Ash.DataLayer

    alias Ash.DataLayer.Simple

    def can?(_resource, {:load_strategy, :inline, _relationship}), do: true
    def can?(resource, feature), do: Simple.can?(resource, feature)

    def default_load_strategy(_resource), do: Process.get(:default_load_strategy, :inline)

    def add_relationship_loads(query, loads, _resource) do
      send(self(), {:relationship_loads, Enum.map(loads, fn {name, _, _} -> name end)})
      {:ok, query}
    end

    defdelegate resource_to_query(resource, domain), to: Simple
    defdelegate run_query(query, resource), to: Simple
    defdelegate limit(query, limit, resource), to: Simple
    defdelegate offset(query, offset, resource), to: Simple
    defdelegate set_tenant(resource, query, tenant), to: Simple
    defdelegate filter(query, filter, resource), to: Simple
    defdelegate sort(query, sort, resource), to: Simple
    defdelegate set_context(resource, query, context), to: Simple
  end

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      allow_unregistered? true
    end
  end

  defmodule Comment do
    @moduledoc false
    use Ash.Resource, domain: Domain, data_layer: DataLayer

    attributes do
      uuid_primary_key :id
      attribute :post_id, :uuid, public?: true
    end

    actions do
      defaults [:read]
    end
  end

  defmodule Tag do
    @moduledoc false
    use Ash.Resource, domain: Domain, data_layer: DataLayer

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read]
    end
  end

  defmodule PostTag do
    @moduledoc false
    use Ash.Resource, domain: Domain, data_layer: DataLayer

    attributes do
      attribute :post_id, :uuid, primary_key?: true, allow_nil?: false, public?: true
      attribute :tag_id, :uuid, primary_key?: true, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read]
    end
  end

  defmodule Post do
    @moduledoc false
    use Ash.Resource, domain: Domain, data_layer: DataLayer

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:read]
    end

    relationships do
      has_many :comments, Comment, public?: true

      many_to_many :tags, Tag do
        public?(true)
        through(PostTag)
        source_attribute_on_join_resource(:post_id)
        destination_attribute_on_join_resource(:tag_id)
      end
    end
  end

  defp read_posts(load, opts \\ []) do
    Post
    |> Ash.DataLayer.Simple.set_data([%Post{id: Ash.UUID.generate()}])
    |> Ash.Query.load(load)
    |> Ash.read(opts)
  end

  test "a many_to_many loads separately, even when the data layer says it can take it" do
    read_posts([:comments, :tags])

    assert_received {:relationship_loads, [:comments]}
  end

  test "Ash.get/3 takes the load_strategy option" do
    post = %Post{id: Ash.UUID.generate()}
    Process.put(:default_load_strategy, :separate)

    Ash.get(Post, post.id, load: [:comments], load_strategy: :inline, context: %{data: [post]})

    assert_received {:relationship_loads, [:comments]}
  end

  test "the read's load_strategy option overrides the data layer's default" do
    for {default, opts, inline?} <- [
          {:inline, [], true},
          {:separate, [], false},
          {:inline, [load_strategy: :separate], false},
          {:separate, [load_strategy: :inline], true}
        ] do
      Process.put(:default_load_strategy, default)
      read_posts([:comments], opts)

      if inline? do
        assert_received {:relationship_loads, [:comments]},
                        "expected an inline load with #{inspect(default: default, opts: opts)}"
      else
        refute_received {:relationship_loads, _},
                        "expected no inline load with #{inspect(default: default, opts: opts)}"
      end
    end
  end
end
