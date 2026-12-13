# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Resource.Expressions do
  @moduledoc false

  @templates [:_actor, :_arg, :_context, :_combinations, :_atomic_ref]
  @request_dependent [
    :now,
    :today,
    :ago,
    :from_now,
    :parent,
    :upsert_conflict,
    :count,
    :first,
    :sum,
    :list,
    :max,
    :min,
    :avg,
    :custom_aggregate
  ]

  def module(resource), do: Module.concat([Ash.Generated.Expressions, resource])

  def __after_compile__(env, _bytecode) do
    resource = env.module
    Ash.Policy.FieldPolicies.generate(resource, env)
    Ash.Policy.ActionPolicies.generate(resource, env)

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

  # Resolves each part of the expression that depends only on the DSL. Parts that hold a request's
  # values (templates, relative time) or take the request's context (calculations, aggregates) are
  # left as written, for hydration to build when the expression is used, around the parts resolved
  # here. Parts on other resources are resolved once those resources are compiled; when one can't
  # be compiled first, such as a resource defined later in the same file, its parts are left too.
  defp resolve(resource, expr) do
    resolved = resolve_part(%{resource: resource, parent_stack: []}, expr)

    case escape(resolved) do
      {:ok, escaped} -> escaped
      :error -> Macro.escape(expr)
    end
  end

  defp resolve_part(scope, expr) do
    if fixed?(scope, expr) do
      case hydrate(expr, scope) do
        {:ok, hydrated} -> hydrated
        _ -> expr
      end
    else
      case expr do
        %Ash.Query.Call{args: args} = call ->
          %{call | args: Enum.map(args, &resolve_part(scope, &1))}

        %Ash.Query.Not{expression: expression} = not_expr ->
          %{not_expr | expression: resolve_part(scope, expression)}

        %Ash.Query.BooleanExpression{left: left, right: right} = boolean ->
          %{boolean | left: resolve_part(scope, left), right: resolve_part(scope, right)}

        %Ash.Query.Exists{expr: inner} = exists ->
          case exists_scope(scope, exists) do
            nil -> exists
            inner_scope -> %{exists | expr: resolve_part(inner_scope, inner)}
          end

        %Ash.Query.Parent{expr: inner} = parent ->
          case parent_scope(scope) do
            nil -> parent
            parent_scope -> %{parent | expr: resolve_part(parent_scope, inner)}
          end

        list when is_list(list) ->
          Enum.map(list, &resolve_part(scope, &1))

        {key, value} when is_atom(key) and key not in @templates ->
          {key, resolve_part(scope, value)}

        other ->
          other
      end
    end
  end

  defp fixed?(scope, expr) do
    case expr do
      %Ash.Query.Ref{attribute: name, relationship_path: path} when is_atom(name) ->
        case related(scope.resource, path || []) do
          nil -> false
          related -> !!Ash.Resource.Info.attribute(related, name)
        end

      %Ash.Query.Ref{} ->
        false

      %Ash.Query.Call{relationship_path: [_ | _]} ->
        false

      %Ash.Query.Call{name: name} when name in @request_dependent ->
        false

      %Ash.Query.Call{name: name, args: args} ->
        !Ash.Resource.Info.calculation(scope.resource, name) and fixed?(scope, args)

      %Ash.Query.Exists{expr: inner} = exists ->
        case exists_scope(scope, exists) do
          nil -> false
          inner_scope -> fixed?(inner_scope, inner)
        end

      %Ash.Query.Parent{expr: inner} ->
        case parent_scope(scope) do
          nil -> false
          parent_scope -> fixed?(parent_scope, inner)
        end

      %Ash.Query.Not{expression: expression} ->
        fixed?(scope, expression)

      %Ash.Query.BooleanExpression{left: left, right: right} ->
        fixed?(scope, left) and fixed?(scope, right)

      %Ash.CustomExpression{} ->
        false

      {template, _} when template in @templates ->
        false

      {:_ref, _, _} ->
        false

      :_tenant ->
        false

      list when is_list(list) ->
        Enum.all?(list, &fixed?(scope, &1))

      {key, value} when is_atom(key) ->
        fixed?(scope, value)

      %{__struct__: _} = struct ->
        not (Map.has_key?(struct, :__predicate__?) or Map.has_key?(struct, :__operator__?) or
               Map.has_key?(struct, :__function__?))

      map when is_map(map) ->
        Enum.all?(map, fn {_key, value} -> fixed?(scope, value) end)

      _ ->
        true
    end
  end

  defp exists_scope(scope, %Ash.Query.Exists{related?: false, resource: resource}) do
    if compiled_resource?(resource) do
      %{resource: resource, parent_stack: [scope.resource | scope.parent_stack]}
    end
  end

  defp exists_scope(scope, %Ash.Query.Exists{at_path: at_path, path: path}) do
    if related = related(scope.resource, (at_path || []) ++ (path || [])) do
      %{resource: related, parent_stack: [scope.resource | scope.parent_stack]}
    end
  end

  defp parent_scope(%{parent_stack: [parent | rest]}), do: %{resource: parent, parent_stack: rest}
  defp parent_scope(_scope), do: nil

  # The resource at the end of `path`, if every resource along it is compiled.
  defp related(resource, path) do
    Enum.reduce_while(path, resource, fn name, resource ->
      with %{destination: destination} <- Ash.Resource.Info.relationship(resource, name),
           true <- compiled_resource?(destination) do
        {:cont, destination}
      else
        _ -> {:halt, nil}
      end
    end)
  end

  # Waits for the module if another file is still compiling it, and is false if it can't be, as
  # for one defined later in the file being compiled.
  defp compiled_resource?(module) do
    is_atom(module) and match?({:module, _}, Code.ensure_compiled(module)) and
      Ash.Resource.Info.resource?(module)
  end

  defp hydrate(expr, scope) do
    Ash.Filter.hydrate_refs(expr, %{
      resource: scope.resource,
      root_resource: scope.resource,
      parent_stack: scope.parent_stack,
      relationship_path: [],
      public?: false,
      eval?: true
    })
  rescue
    _ -> :error
  end

  defp escape(term) do
    {:ok, Macro.escape(term)}
  rescue
    ArgumentError -> :error
  end
end
