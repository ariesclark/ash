# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Test.Policy.FieldPolicy.FilterCheckOrFailedCheckTest do
  use ExUnit.Case, async: true

  alias Ash.Test.Domain, as: Domain

  defmodule Member do
    use Ash.Resource,
      domain: Domain,
      data_layer: Ash.DataLayer.Ets,
      authorizers: [Ash.Policy.Authorizer]

    attributes do
      uuid_primary_key :id
      attribute :admin?, :boolean, public?: true, default: false
      attribute :nickname, :string, public?: true
    end

    actions do
      defaults [:read, create: :*]
    end

    policies do
      policy always() do
        authorize_if always()
      end
    end

    field_policies do
      field_policy :nickname do
        authorize_if expr(id == ^actor(:id))
        authorize_if actor_attribute_equals(:admin?, true)
      end

      field_policy :admin? do
        authorize_if always()
      end
    end
  end

  test "a field is shown on the actor's own row when the check after its filter check fails" do
    member = Ash.create!(Member, %{nickname: "mine"}, authorize?: false)
    other = Ash.create!(Member, %{nickname: "theirs"}, authorize?: false)

    nicknames = Member |> Ash.read!(actor: member) |> Map.new(&{&1.id, &1.nickname})

    assert nicknames[member.id] == "mine"
    assert %Ash.ForbiddenField{field: :nickname} = nicknames[other.id]
  end
end
