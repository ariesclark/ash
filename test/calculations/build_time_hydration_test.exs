# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Test.Calculations.BuildTimeHydrationTest do
  @moduledoc """
  An expression calculation that reads only its resource's own fields is hydrated when the
  resource compiles, with its templates filled in per read. A value filled in after hydrating
  must still be cast, as hydrating the filled expression would.
  """
  use ExUnit.Case, async: true

  require Ash.Query

  defmodule Domain do
    @moduledoc false
    use Ash.Domain

    resources do
      allow_unregistered? true
    end
  end

  defmodule Score do
    @moduledoc false
    use Ash.Resource,
      domain: Ash.Test.Calculations.BuildTimeHydrationTest.Domain,
      data_layer: Ash.DataLayer.Ets

    ets do
      private? true
    end

    actions do
      default_accept :*
      defaults [:read, create: :*]
    end

    attributes do
      uuid_primary_key :id
      attribute :points, :integer, public?: true
    end

    calculations do
      calculate :above_actor_minimum?, :boolean, expr(points > ^actor(:minimum)), public?: true
    end
  end

  test "the resource holds its own-field calculations hydrated" do
    assert {_expression, _type, _constraints, %_{}} =
             Score.__ash_hydrated_calculation__(:above_actor_minimum?)
  end

  test "an actor value filled in after hydration is cast to the attribute's type" do
    Score |> Ash.Changeset.for_create(:create, %{points: 5}) |> Ash.create!()

    # "3" is a string: compared uncast with the integer 5, it is never smaller.
    for actor <- [%{minimum: "3"}, %{minimum: 3}] do
      assert [%{above_actor_minimum?: true}] =
               Score
               |> Ash.Query.load(:above_actor_minimum?)
               |> Ash.read!(actor: actor, authorize?: false)
    end
  end
end
