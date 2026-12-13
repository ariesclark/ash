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

  def module(resource), do: Module.concat([Ash.Generated.FieldPolicies, resource])

  def generate(resource, env) do
    for {module, contents} <- modules(resource) do
      Module.create(module, contents, Macro.Env.location(env))
    end
  end

  @doc false
  # The generated code, formatted, exactly as `generate/2` compiles it.
  def source(resource) do
    resource
    |> modules()
    |> Enum.map_join("\n\n", fn {module, contents} ->
      quote(do: defmodule(unquote(module), do: unquote(contents)))
      |> Macro.to_string()
      |> Code.format_string!()
      |> IO.iodata_to_binary()
    end)
  end

  # Each module to generate and its contents: a module per group, then the resource's module.
  defp modules(resource) do
    groups =
      resource
      |> Spark.Dsl.Extension.get_persisted(:fields_to_field_policies)
      |> Kernel.||(%{})
      |> Enum.group_by(fn {_field, policies} -> policies end, fn {field, _} -> field end)

    if groups == [] do
      []
    else
      module = module(resource)
      expressions = Ash.Policy.Info.field_policy_expressions(resource)

      # Groups whose policies come to the same expression share a module.
      groups =
        groups
        |> Enum.group_by(fn {policies, _fields} ->
          Map.get(expressions, policies) || Policy.static_expression(policies, resource, nil)
        end)
        |> Enum.map(fn {expression, [{policies, _} | _] = groups} ->
          {expression, policies, Enum.sort(Enum.flat_map(groups, fn {_, fields} -> fields end))}
        end)
        |> Enum.sort_by(fn {_expression, _policies, fields} -> fields end)
        |> Enum.with_index()

      {group_modules, state} =
        Enum.map_reduce(groups, %{checks: %{}, leaf: :slot}, fn {{expression, policies, fields},
                                                                 index},
                                                                state ->
          group_module = Module.concat(module, "Group#{index}")
          state = Map.merge(state, %{resource: resource, used: []})
          {body, state} = node(expression, true, state)
          used = state.used |> Enum.uniq() |> Enum.sort() |> Enum.map(&{:"check_#{&1}", 1})

          contents =
            quote do
              @moduledoc unquote(group_doc(policies))
              unquote(if used != [], do: quote(do: import(unquote(module), only: unquote(used))))
              def policies, do: unquote(Macro.escape(policies))
              def decide(var!(authorizer)), do: unquote(body)
            end

          {{group_module, fields, contents}, state}
        end)

      group_clauses =
        for {group_module, fields, _contents} <- group_modules do
          quote do
            def group(field) when field in unquote(fields), do: unquote(group_module)
          end
        end

      slots = Enum.sort_by(state.checks, fn {_check, slot} -> slot end)
      checks = Enum.map(slots, fn {check, _slot} -> check end)

      contents =
        quote do
          @moduledoc false
          def primary_key, do: unquote(Ash.Resource.Info.primary_key(resource))

          def only_public?,
            do: unquote(Ash.Policy.Info.private_fields_policy(resource) == :show)

          unquote_splicing(group_clauses)
          def group(_field), do: nil

          # The checks the groups run, by slot: each runs at most once per request, and its result
          # is kept in that slot of `authorizer.check_results` for the other groups that use it.
          def checks, do: unquote(Macro.escape(List.to_tuple(checks)))
          def results, do: unquote(Macro.escape(:erlang.make_tuple(length(checks), :unset)))

          unquote_splicing(Enum.map(slots, &slot_function/1))

          defp result(:unknown, slot, authorizer), do: {elem(checks(), slot), authorizer}
          defp result(value, _slot, authorizer), do: {value, authorizer}
        end

      # The resource's module first: each group imports its checks from it.
      [
        {module, contents}
        | Enum.map(group_modules, fn {group_module, _fields, contents} ->
            {group_module, contents}
          end)
      ]
    end
  end

  defp group_doc(policies) do
    case policies |> Enum.map(& &1.description) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] -> false
      descriptions -> Enum.join(descriptions, "; ")
    end
  end

  @doc false
  # The expression as code that folds its checks with the request's facts, as `fold_constants`
  # does, giving `{value, authorizer}` (see `Ash.Policy.ActionPolicies`).
  def fold_code(expression, resource) do
    {body, _state} = node(expression, true, %{checks: %{}, resource: resource, leaf: :fact})
    body
  end

  # The expression as code that gives `{value, authorizer}`, where the value is a boolean or what
  # is left of the expression. It decides as `fold_constants` does, in the same order: an
  # `and`/`or` runs its right side only when its left side doesn't settle it.
  defp node(check, simplify?, state) when is_variable(check) do
    with true <- simplify?,
         {:ok, simplified} when simplified != check <- simplified(check, state.resource) do
      node(simplified, false, state)
    else
      :error ->
        {quote(do: Ash.Policy.Policy.fold_check(unquote(Macro.escape(check)), var!(authorizer))),
         state}

      _ when state.leaf == :fact ->
        {quote(do: Ash.Policy.Policy.fold_fact(unquote(Macro.escape(check)), var!(authorizer))),
         state}

      _ ->
        slot(check, state)
    end
  end

  defp node(value, _simplify?, state) when is_boolean(value) do
    {quote(do: {unquote(value), var!(authorizer)}), state}
  end

  # A chain of `and`s or of `or`s runs its operands in order, as one sequence of steps, until one
  # settles it: false for `and`, true for `or`. What the others leave is combined as it goes.
  defp node(b(_left and _right) = expression, _simplify?, state),
    do: chain(:and, operands(expression, :and), state)

  defp node(b(_left or _right) = expression, _simplify?, state),
    do: chain(:or, operands(expression, :or), state)

  defp node(b(not inner), _simplify?, state) do
    {inner, state} = node(inner, true, state)

    {quote do
       case unquote(inner) do
         {value, authorizer} when is_boolean(value) -> {not value, authorizer}
         {inner, authorizer} -> {{:not, inner}, authorizer}
       end
     end, state}
  end

  defp operands(b(left and right), :and), do: operands(left, :and) ++ operands(right, :and)
  defp operands(b(left or right), :or), do: operands(left, :or) ++ operands(right, :or)
  defp operands(expression, _operator), do: [expression]

  defp chain(operator, [first | rest], state) do
    {first, state} = node(first, true, state)

    {rest, state} =
      Enum.map_reduce(rest, state, fn operand, state -> node(operand, true, state) end)

    settles = operator == :or
    combine = if settles, do: :either, else: :both

    steps =
      rest
      |> Enum.reverse()
      |> Enum.reduce(nil, fn operand, next ->
        continue =
          if next do
            quote do
              residual = Ash.Policy.FieldPolicies.unquote(combine)(residual, value)
              unquote(next)
            end
          else
            quote do
              {Ash.Policy.FieldPolicies.unquote(combine)(residual, value), var!(authorizer)}
            end
          end

        quote do
          case unquote(operand) do
            {unquote(settles), authorizer} -> {unquote(settles), authorizer}
            {value, var!(authorizer)} -> unquote(continue)
          end
        end
      end)

    {quote do
       case unquote(first) do
         {unquote(settles), authorizer} -> {unquote(settles), authorizer}
         {residual, var!(authorizer)} -> unquote(steps)
       end
     end, state}
  end

  @doc false
  # What is left of an `and` whose sides aren't false, and of an `or` whose sides aren't true.
  def both(true, right), do: right
  def both(left, true), do: left
  def both(left, right), do: {:and, left, right}

  @doc false
  def either(false, right), do: right
  def either(left, false), do: left
  def either(left, right), do: {:or, left, right}

  # Each check gets a slot, and a function in the resource's module that runs it at most once per
  # request: the first node to need it calls its `strict_check/3` and keeps the result in the slot
  # for the others.
  defp slot(check, state) do
    {slot, state} =
      case state.checks do
        %{^check => slot} ->
          {slot, state}

        checks ->
          slot = map_size(checks)
          {slot, %{state | checks: Map.put(checks, check, slot)}}
      end

    {quote(do: unquote(:"check_#{slot}")(var!(authorizer))), %{state | used: [slot | state.used]}}
  end

  defp slot_function({{check_module, check_opts} = check, slot}) do
    quote do
      @doc unquote(check_label(check))
      def unquote(:"check_#{slot}")(authorizer) do
        case elem(authorizer.check_results, unquote(slot)) do
          :unset ->
            value =
              Ash.Policy.FieldPolicies.strict_check(
                unquote(check_module),
                unquote(Macro.escape(check_opts)),
                authorizer
              )

            result(value, unquote(slot), %{
              authorizer
              | check_results: put_elem(authorizer.check_results, unquote(slot), value)
            })

          value ->
            result(value, unquote(slot), authorizer)
        end
      end
    end
  end

  defp check_label({check_module, check_opts}) do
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

  @doc false
  def strict_check(check_module, check_opts, authorizer) do
    if check_module.requires_original_data?(authorizer, check_opts) and
         Policy.missing_original_data?(authorizer) do
      throw(
        {:error, authorizer,
         Ash.Error.Forbidden.InitialDataRequired.exception(
           source:
             "check: #{Ash.Policy.Check.describe(check_module, check_opts)} requires initial data"
         )}
      )
    end

    case check_module.strict_check(authorizer.actor, authorizer, check_opts) do
      {:ok, value} when is_boolean(value) or value == :unknown ->
        value

      {:error, error} ->
        throw({:error, authorizer, Ash.Error.to_ash_error(error)})

      _invalid ->
        # Raises the error an invalid return gets everywhere else.
        Ash.Policy.Check.strict_check(check_module, authorizer.actor, authorizer, check_opts)
    end
  end

  @doc false
  # Decides one group of fields: `{:authorized, authorizer}`, `{:filter, authorizer, filter}`, or
  # `{:error, error}` when the fields can't be shown.
  def decide(resource, group, authorizer, fields) do
    module = module(resource)

    authorizer = %{
      authorizer
      | for_fields: fields,
        check_results: authorizer.check_results || module.results()
    }

    {value, authorizer} = if group, do: group.decide(authorizer), else: {false, authorizer}
    authorizer = with_logged_facts(authorizer, module)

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

  # The policy breakdown log reads check results from `facts`, so they are put there only when it is
  # logged.
  defp with_logged_facts(authorizer, module) do
    if Ash.Policy.Info.log_successful_policy_breakdowns() ||
         authorizer.subject.context[:private][:authorizer_log?] do
      facts =
        module.checks()
        |> Tuple.to_list()
        |> Enum.zip(Tuple.to_list(authorizer.check_results))
        |> Enum.reject(fn {_check, value} -> value == :unset end)
        |> Map.new()

      %{authorizer | facts: Map.merge(authorizer.facts, facts)}
    else
      authorizer
    end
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
