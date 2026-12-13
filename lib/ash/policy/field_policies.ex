# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Policy.FieldPolicies do
  @moduledoc false

  # Generates, for each resource with field policies, a module that decides each group of fields
  # (the fields that share the same field policies). Each group's simplified expression, built at
  # compile time, becomes a function per node: checks are folded with the request's facts in the
  # order the expression gives, and whatever can't be decided from them becomes a filter.

  import Crux.Expression, only: [b: 1, is_variable: 1]

  alias Ash.Policy.Policy

  def module(resource), do: Module.concat([Ash.Generated, resource, FieldPolicies])

  def generate(resource, env) do
    groups =
      resource
      |> Spark.Dsl.Extension.get_persisted(:fields_to_field_policies)
      |> Kernel.||(%{})
      |> Enum.group_by(fn {_field, policies} -> policies end, fn {field, _} -> field end)
      |> Enum.sort_by(fn {_policies, fields} -> Enum.sort(fields) end)
      |> Enum.with_index()

    if groups != [] do
      expressions = Ash.Policy.Info.field_policy_expressions(resource)

      group_clauses =
        for {{_policies, fields}, id} <- groups, field <- Enum.sort(fields) do
          quote do
            def group(unquote(field)), do: unquote(id)
          end
        end

      decide_clauses =
        for {{policies, _fields}, id} <- groups do
          expression =
            Map.get(expressions, policies) || Policy.static_expression(policies, resource, nil)

          {root, nodes} = nodes(expression, resource, id)

          quote do
            def decide(unquote(id), authorizer), do: unquote(root)(authorizer)
            unquote_splicing(nodes)
          end
        end

      Module.create(
        module(resource),
        quote do
          @moduledoc false
          unquote_splicing(group_clauses)
          def group(_field), do: nil
          def decide(nil, authorizer), do: {false, authorizer}
          unquote_splicing(decide_clauses)
        end,
        Macro.Env.location(env)
      )
    end
  end

  # One function per node of the expression, so that a node reached from both sides of an
  # `and`/`or` is generated once. Each returns `{value, authorizer}`, where the value is a boolean
  # or what is left of the node's expression.
  defp nodes(expression, resource, id) do
    {name, nodes, _counter} = node(expression, {resource, id, true}, [], 0)
    {name, Enum.reverse(nodes)}
  end

  # Each function is named for what it decides, so the generated code and stack traces read as the
  # policy does.
  defp name(id, counter, label) do
    name = "#{id}.#{counter} #{label}"
    String.to_atom(if byte_size(name) > 200, do: binary_part(name, 0, 197) <> "...", else: name)
  end

  defp label(value) when is_boolean(value), do: to_string(value)
  defp label(b(_ and _)), do: "and"
  defp label(b(_ or _)), do: "or"
  defp label(b(not _)), do: "not"

  defp label({check_module, check_opts}) do
    Ash.Policy.Check.describe(check_module, check_opts)
  rescue
    _ -> inspect(check_module)
  end

  # A check's `simplify/2` depends only on the check and the resource, so it is applied here
  # instead of for every request, when the check's module is compiled.
  defp simplified({check_module, _opts} = check, resource) do
    if match?({:module, _}, Code.ensure_compiled(check_module)) do
      if function_exported?(check_module, :simplify, 2) do
        {:ok, Ash.Policy.Check.simplify(check_module, check, %{resource: resource})}
      else
        {:ok, check}
      end
    else
      :error
    end
  rescue
    _ -> :error
  end

  defp node(expression, {resource, id, simplify?} = group, nodes, counter) do
    name = name(id, counter, label(expression))
    counter = counter + 1

    {body, nodes, counter} =
      case expression do
        value when is_boolean(value) ->
          {quote(do: {unquote(value), var!(authorizer)}), nodes, counter}

        b(left and right) ->
          {left, nodes, counter} = node(left, group, nodes, counter)
          {right, nodes, counter} = node(right, group, nodes, counter)

          {quote do
             case unquote(left)(var!(authorizer)) do
               {false, authorizer} ->
                 {false, authorizer}

               {true, authorizer} ->
                 unquote(right)(authorizer)

               {left, authorizer} ->
                 case unquote(right)(authorizer) do
                   {false, authorizer} -> {false, authorizer}
                   {true, authorizer} -> {left, authorizer}
                   {right, authorizer} -> {{:and, left, right}, authorizer}
                 end
             end
           end, nodes, counter}

        b(left or right) ->
          {left, nodes, counter} = node(left, group, nodes, counter)
          {right, nodes, counter} = node(right, group, nodes, counter)

          {quote do
             case unquote(left)(var!(authorizer)) do
               {true, authorizer} ->
                 {true, authorizer}

               {false, authorizer} ->
                 unquote(right)(authorizer)

               {left, authorizer} ->
                 case unquote(right)(authorizer) do
                   {true, authorizer} -> {true, authorizer}
                   {false, authorizer} -> {left, authorizer}
                   {right, authorizer} -> {{:or, left, right}, authorizer}
                 end
             end
           end, nodes, counter}

        b(not inner) ->
          {inner, nodes, counter} = node(inner, group, nodes, counter)

          {quote do
             case unquote(inner)(var!(authorizer)) do
               {value, authorizer} when is_boolean(value) -> {not value, authorizer}
               {inner, authorizer} -> {{:not, inner}, authorizer}
             end
           end, nodes, counter}

        check when is_variable(check) and not simplify? ->
          {fold_fact(check), nodes, counter}

        check when is_variable(check) ->
          case simplified(check, resource) do
            {:ok, ^check} ->
              {fold_fact(check), nodes, counter}

            {:ok, simplified} ->
              {inner, nodes, counter} = node(simplified, {resource, id, false}, nodes, counter)
              {quote(do: unquote(inner)(var!(authorizer))), nodes, counter}

            :error ->
              {quote(
                 do: Ash.Policy.Policy.fold_check(unquote(Macro.escape(check)), var!(authorizer))
               ), nodes, counter}
          end
      end

    function =
      quote do
        defp unquote(name)(var!(authorizer)), do: unquote(body)
      end

    {name, [function | nodes], counter}
  end

  defp fold_fact(check) do
    quote(do: Ash.Policy.Policy.fold_fact(unquote(Macro.escape(check)), var!(authorizer)))
  end

  @doc false
  # Decides one group of fields: `{:authorized, authorizer}`, `{:filter, authorizer, filter}`, or
  # `{:error, error}` when the fields can't be shown.
  def decide(resource, group, authorizer, fields) do
    authorizer = %{authorizer | for_fields: fields}

    {value, authorizer} = module(resource).decide(group, authorizer)

    case simplify(value, authorizer) do
      true ->
        {:authorized, authorizer}

      false ->
        {:error, :forbidden}

      residual ->
        filter = to_filter(residual, true, authorizer, fields)

        with {:ok, %Ash.Filter{expression: filter}} <- Ash.Filter.parse(resource, filter) do
          {:filter, %{authorizer | solver_statement: residual}, filter}
        end
    end
  catch
    {:error, _authorizer, error} -> {:error, Ash.Error.to_ash_error(error)}
  end

  defp simplify(value, _authorizer) when is_boolean(value), do: value

  # A single check, or its negation, is already as simple as it gets, and has nothing to imply.
  defp simplify(check, _authorizer) when is_variable(check), do: strict_unknowns(check)

  defp simplify(b(not check) = residual, _authorizer) when is_variable(check),
    do: strict_unknowns(residual)

  defp simplify(residual, authorizer) do
    residual
    |> Policy.simplify_residual(authorizer.resource)
    |> strict_unknowns()
  end

  # A scenario that needs a check with `access_type: :strict` whose result is unknown can't
  # happen, so the expression must hold whatever that check's result is.
  defp strict_unknowns(residual) do
    case Enum.find(variables(residual), fn {_check, opts} -> opts[:access_type] == :strict end) do
      nil ->
        residual

      check ->
        b(substitute(residual, check, true) and substitute(residual, check, false))
        |> Crux.Expression.simplify()
        |> strict_unknowns()
    end
  end

  defp variables(expression) do
    {_, variables} =
      Crux.Expression.postwalk(expression, [], fn
        check, acc when is_variable(check) -> {check, [check | acc]}
        other, acc -> {other, acc}
      end)

    Enum.uniq(variables)
  end

  defp substitute(expression, check, value) do
    Crux.Expression.postwalk(expression, fn
      ^check -> value
      other -> other
    end)
  end

  # The residual as a filter, with negations pushed down to the checks, as the filter built from
  # each satisfying scenario has them.
  defp to_filter(value, positive?, _authorizer, _fields) when is_boolean(value),
    do: value == positive?

  defp to_filter(b(left and right), positive?, authorizer, fields) do
    [
      {if(positive?, do: :and, else: :or),
       [
         to_filter(left, positive?, authorizer, fields),
         to_filter(right, positive?, authorizer, fields)
       ]}
    ]
  end

  defp to_filter(b(left or right), positive?, authorizer, fields) do
    [
      {if(positive?, do: :or, else: :and),
       [
         to_filter(left, positive?, authorizer, fields),
         to_filter(right, positive?, authorizer, fields)
       ]}
    ]
  end

  defp to_filter(b(not inner), positive?, authorizer, fields),
    do: to_filter(inner, not positive?, authorizer, fields)

  defp to_filter({check_module, check_opts}, positive?, authorizer, fields) do
    if Ash.Policy.Check.type(check_module) == :filter and
         check_opts[:access_type] in [:filter, :runtime] do
      case Ash.Policy.Authorizer.resolve_auto_filter(
             check_module,
             check_opts,
             authorizer,
             if(positive?, do: :positive, else: :negative)
           ) do
        :unknown -> runtime_check_required!(fields)
        filter -> filter
      end
    else
      runtime_check_required!(fields)
    end
  end

  defp runtime_check_required!(fields) do
    raise """
    Detected necessity for a runtime check for a field policy for fields #{inspect(fields)}.

    Field policies must currently use only filter checks or simple checks.
    """
  end
end
