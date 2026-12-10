# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Test.Actions.Read.DataLayerQueryTest do
  @moduledoc false
  use ExUnit.Case, async: true

  defmodule Domain do
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      allow_unregistered? true
    end
  end

  defmodule Post do
    use Ash.Resource, domain: Domain, data_layer: Ash.DataLayer.Ets

    ets do
      private? true
    end

    multitenancy do
      strategy :attribute
      attribute :org_id
    end

    attributes do
      uuid_primary_key :id
      attribute :org_id, :uuid, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read]

      read :before_action_error do
        prepare fn query, _ ->
          Ash.Query.before_action(
            query,
            &Ash.Query.add_error(
              &1,
              Ash.Error.Query.InvalidQuery.exception(message: "before action failed")
            )
          )
        end
      end
    end
  end

  test "a query without its required tenant returns the error" do
    assert {:error, %Ash.Error.Invalid{} = error} =
             Ash.data_layer_query(Ash.Query.for_read(Post, :read))

    assert Exception.message(error) =~ "require a tenant"
  end

  test "a query whose before action hook adds an error returns it" do
    query = Ash.Query.for_read(Post, :before_action_error, %{}, tenant: Ash.UUID.generate())

    assert {:error, %Ash.Error.Invalid{} = error} = Ash.data_layer_query(query)
    assert Exception.message(error) =~ "before action failed"
  end
end
