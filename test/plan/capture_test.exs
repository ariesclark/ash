# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Test.Plan.CaptureTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Ash.Plan.Capture
  alias Ash.Test.Domain, as: Domain

  defmodule Author do
    @moduledoc false
    use Ash.Resource, domain: Domain, data_layer: Ash.DataLayer.Ets

    ets do
      private? true
    end

    actions do
      default_accept :*
      defaults [:read, create: :*]
    end

    attributes do
      uuid_primary_key :id
      attribute :name, :string, public?: true
    end

    relationships do
      has_many :posts, Ash.Test.Plan.CaptureTest.Post, public?: true
    end
  end

  defmodule Post do
    @moduledoc false
    use Ash.Resource,
      domain: Domain,
      data_layer: Ash.DataLayer.Ets,
      authorizers: [Ash.Policy.Authorizer]

    ets do
      private? true
    end

    actions do
      default_accept :*
      defaults [:read, create: :*]
    end

    policies do
      policy action_type(:read) do
        authorize_if expr(published or author_id == ^actor(:id))
      end
    end

    field_policies do
      field_policy :secret do
        authorize_if expr(author_id == ^actor(:id))
      end

      field_policy :* do
        authorize_if always()
      end
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, public?: true
      attribute :secret, :string, public?: true
      attribute :published, :boolean, public?: true, default: false
    end

    calculations do
      calculate :shout, :string, expr(title <> "!"), public?: true
    end

    relationships do
      belongs_to :author, Author, public?: true
    end
  end

  setup do
    alice = Ash.create!(Author, %{name: "alice"}, authorize?: false)
    bob = Ash.create!(Author, %{name: "bob"}, authorize?: false)

    for {author, title, published} <- [
          {alice, "a1", true},
          {alice, "a2", false},
          {bob, "b1", true},
          {bob, "b2", false}
        ] do
      Ash.create!(
        Post,
        %{title: title, secret: "s-" <> title, published: published, author_id: author.id},
        authorize?: false
      )
    end

    %{alice: alice}
  end

  test "a captured read finished with rows fetched elsewhere matches a normal read", %{
    alice: alice
  } do
    query =
      Post
      |> Ash.Query.for_read(:read, %{}, actor: alice)
      |> Ash.Query.load([:shout, :author])
      |> Ash.Query.sort(:title)

    expected = Ash.read!(query, actor: alice)

    assert {:ok, captured} = Capture.build(query, actor: alice)

    rows = fn -> Ash.DataLayer.run_query(captured.data_layer_query, Post) end
    assert {:ok, results} = Ash.Actions.Read.run_captured(captured, :general, rows)

    assert Enum.map(results, &{&1.title, &1.secret, &1.shout, &1.author.name}) ==
             [
               {"a1", "s-a1", "a1!", "alice"},
               {"a2", "s-a2", "a2!", "alice"},
               {"b1", %Ash.ForbiddenField{field: :secret, type: :attribute}, "b1!", "bob"}
             ]

    assert results == expected
  end
end
