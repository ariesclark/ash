# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Resource.Expressions do
  @moduledoc false

  @templates [:_actor, :_arg, :_context, :_combinations, :_atomic_ref]

  def module(resource), do: Module.concat([Ash.Generated, resource, Expressions])

  def __after_compile__(env, _bytecode) do
    resource = env.module

    clauses =
      for %{name: name, calculation: {Ash.Resource.Calculation.Expression, opts}} <-
            Ash.Resource.Info.calculations(resource) do
        quote do
          def calculation(unquote(name)), do: unquote(resolve(resource, opts[:expr]))
        end
      end

    if clauses != [] do
      Module.create(
        module(resource),
        quote do
          @moduledoc false
          unquote_splicing(clauses)
        end,
        Macro.Env.location(env)
      )
    end
  end

  # Resolves each part of the expression that depends only on the resource's DSL. Parts that hold
  # a request's values (templates, relative time) or reach elsewhere (relationships, aggregates,
  # calculations, which take the request's context) are left as written, for hydration to build
  # when the expression is used, around the parts resolved here.
  defp resolve(resource, expr) do
    resolved = resolve_part(resource, expr)

    case escape(resolved) do
      {:ok, escaped} -> escaped
      :error -> Macro.escape(expr)
    end
  end

  defp resolve_part(resource, expr) do
    if fixed?(resource, expr) do
      case hydrate(expr, %{resource: resource, public?: false, eval?: true}) do
        {:ok, hydrated} -> hydrated
        _ -> expr
      end
    else
      case expr do
        %Ash.Query.Call{args: args} = call ->
          %{call | args: Enum.map(args, &resolve_part(resource, &1))}

        %Ash.Query.Not{expression: expression} = not_expr ->
          %{not_expr | expression: resolve_part(resource, expression)}

        %Ash.Query.BooleanExpression{left: left, right: right} = boolean ->
          %{boolean | left: resolve_part(resource, left), right: resolve_part(resource, right)}

        list when is_list(list) ->
          Enum.map(list, &resolve_part(resource, &1))

        {key, value} when is_atom(key) and key not in @templates ->
          {key, resolve_part(resource, value)}

        other ->
          other
      end
    end
  end

  defp fixed?(resource, expr) do
    is_nil(
      Ash.Filter.find(
        expr,
        fn
          %Ash.Query.Ref{relationship_path: [_ | _]} ->
            true

          %Ash.Query.Ref{attribute: name} when is_atom(name) ->
            !Ash.Resource.Info.attribute(resource, name)

          %Ash.Query.Ref{} ->
            true

          %Ash.Query.Call{relationship_path: [_ | _]} ->
            true

          %Ash.Query.Call{name: name} when name in [:now, :today, :ago, :from_now] ->
            true

          %Ash.Query.Call{name: name, args: args} ->
            !!Ash.Resource.Info.calculation(resource, name) and Enum.count(args) <= 1

          %Ash.Query.Exists{} ->
            true

          %Ash.Query.Parent{} ->
            true

          {template, _} when template in @templates ->
            true

          {:_ref, _, _} ->
            true

          :_tenant ->
            true

          _ ->
            false
        end,
        true,
        true,
        true
      )
    )
  end

  defp hydrate(expr, context) do
    Ash.Filter.hydrate_refs(expr, context)
  rescue
    _ -> :error
  end

  defp escape(term) do
    {:ok, Macro.escape(term)}
  rescue
    ArgumentError -> :error
  end
end
