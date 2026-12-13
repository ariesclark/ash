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

      {decide_clauses, state} =
        Enum.map_reduce(groups, %{checks: %{}}, fn {{policies, _fields}, id}, state ->
          expression =
            Map.get(expressions, policies) || Policy.static_expression(policies, resource, nil)

          state = Map.merge(state, %{resource: resource, group: id, nodes: [], counter: 0})
          {root, state} = node(expression, true, state)

          {quote do
             def decide(unquote(id), authorizer), do: unquote(root)(authorizer)
             unquote_splicing(Enum.reverse(state.nodes))
           end, state}
        end)

      slots = Enum.sort_by(state.checks, fn {_check, {slot, _name}} -> slot end)
      checks = Enum.map(slots, fn {check, _slot} -> check end)

      Module.create(
        module(resource),
        quote do
          @moduledoc false
          unquote_splicing(group_clauses)
          def group(_field), do: nil

          # The checks the groups run, by slot: each runs at most once per request, and its result
          # is kept in that slot of `authorizer.check_results` for the other groups that use it.
          def checks, do: unquote(Macro.escape(List.to_tuple(checks)))
          def results, do: unquote(Macro.escape(:erlang.make_tuple(length(checks), :unset)))

          def decide(nil, authorizer), do: {false, authorizer}
          unquote_splicing(decide_clauses)
          unquote_splicing(Enum.map(slots, &slot_function/1))

          defp result(:unknown, slot, authorizer), do: {elem(checks(), slot), authorizer}
          defp result(value, _slot, authorizer), do: {value, authorizer}
        end,
        Macro.Env.location(env)
      )
    end
  end

  # One function per node of the expression. Each returns `{value, authorizer}`, where the value
  # is a boolean or what is left of the node's expression.
  defp node(check, simplify?, state) when is_variable(check) do
    with true <- simplify?,
         {:ok, simplified} when simplified != check <- simplified(check, state.resource) do
      node(simplified, false, state)
    else
      :error -> fallback(check, state)
      _ -> slot(check, state)
    end
  end

  defp node(expression, _simplify?, state) do
    name = name("#{state.group}.#{state.counter}", label(expression))
    state = %{state | counter: state.counter + 1}

    {body, state} =
      case expression do
        value when is_boolean(value) ->
          {quote(do: {unquote(value), var!(authorizer)}), state}

        b(left and right) ->
          {left, state} = node(left, true, state)
          {right, state} = node(right, true, state)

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
           end, state}

        b(left or right) ->
          {left, state} = node(left, true, state)
          {right, state} = node(right, true, state)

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
           end, state}

        b(not inner) ->
          {inner, state} = node(inner, true, state)

          {quote do
             case unquote(inner)(var!(authorizer)) do
               {value, authorizer} when is_boolean(value) -> {not value, authorizer}
               {inner, authorizer} -> {{:not, inner}, authorizer}
             end
           end, state}
      end

    function =
      quote do
        defp unquote(name)(var!(authorizer)), do: unquote(body)
      end

    {name, %{state | nodes: [function | state.nodes]}}
  end

  # A check whose module isn't compiled yet is simplified when it runs.
  defp fallback(check, state) do
    name = name("#{state.group}.#{state.counter}", label(check))

    function =
      quote do
        defp unquote(name)(authorizer),
          do: Ash.Policy.Policy.fold_check(unquote(Macro.escape(check)), authorizer)
      end

    {name, %{state | counter: state.counter + 1, nodes: [function | state.nodes]}}
  end

  # Each check gets a slot, and a function that runs it at most once per request: the first node
  # to need it calls its `strict_check/3` and keeps the result in the slot for the others.
  defp slot(check, state) do
    case state.checks do
      %{^check => {_slot, name}} ->
        {name, state}

      checks ->
        slot = map_size(checks)
        name = name("check #{slot}", label(check))
        {name, %{state | checks: Map.put(checks, check, {slot, name})}}
    end
  end

  defp slot_function({{check_module, check_opts}, {slot, name}}) do
    quote do
      defp unquote(name)(authorizer) do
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

  # Each function is named for what it decides, so the generated code and stack traces read as the
  # policy does.
  defp name(prefix, label) do
    name = "#{prefix} #{label}"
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

    {value, authorizer} = module.decide(group, authorizer)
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
