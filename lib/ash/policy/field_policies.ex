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

    if groups != [] do
      module = module(resource)
      expressions = Ash.Policy.Info.field_policy_expressions(resource)

      # Groups whose policies come to the same expression share a module.
      groups =
        groups
        |> Enum.group_by(fn {policies, _fields} ->
          Map.get(expressions, policies) || Policy.static_expression(policies, resource, nil)
        end)
        |> Enum.map(fn {expression, [{policies, _} | _] = groups} ->
          {expression, policies, Enum.flat_map(groups, fn {_, fields} -> fields end)}
        end)
        |> Enum.sort_by(fn {_expression, _policies, fields} -> Enum.sort(fields) end)

      {group_modules, state} =
        Enum.map_reduce(
          groups,
          %{checks: %{}, check_names: MapSet.new(), modules: MapSet.new()},
          fn
            {expression, policies, fields}, state ->
              {group_module, state} = group_module(module, policies, fields, state)

              state =
                Map.merge(state, %{
                  resource: resource,
                  parent: module,
                  names: MapSet.new(),
                  nodes: []
                })

              {root, state} = node(expression, true, state)

              Module.create(
                group_module,
                quote do
                  @moduledoc false
                  def decide(var!(authorizer)), do: unquote(call(root))
                  unquote_splicing(Enum.reverse(state.nodes))
                end,
                Macro.Env.location(env)
              )

              {{group_module, fields}, state}
          end
        )

      group_clauses =
        for {group_module, fields} <- group_modules, field <- Enum.sort(fields) do
          quote do
            def group(unquote(field)), do: unquote(group_module)
          end
        end

      slots = Enum.sort_by(state.checks, fn {_check, {slot, _name}} -> slot end)
      checks = Enum.map(slots, fn {check, _slot} -> check end)

      Module.create(
        module,
        quote do
          @moduledoc false
          unquote_splicing(group_clauses)
          def group(_field), do: nil

          # The checks the groups run, by slot: each runs at most once per request, and its result
          # is kept in that slot of `authorizer.check_results` for the other groups that use it.
          def checks, do: unquote(Macro.escape(List.to_tuple(checks)))
          def results, do: unquote(Macro.escape(:erlang.make_tuple(length(checks), :unset)))

          unquote_splicing(Enum.map(slots, &slot_function/1))

          defp result(:unknown, slot, authorizer), do: {elem(checks(), slot), authorizer}
          defp result(value, _slot, authorizer), do: {value, authorizer}
        end,
        Macro.Env.location(env)
      )
    end
  end

  # Each group of fields is its own module, named for its policies' descriptions, or else for
  # its fields: `...User.FieldPolicies.EmailPhoneNumberAnd10More`.
  defp group_module(module, policies, fields, state) do
    base =
      case Enum.map(policies, & &1.description) |> Enum.reject(&is_nil/1) do
        [] ->
          case Enum.sort(fields) do
            [field] -> to_string(field)
            [first, second] -> "#{first}_#{second}"
            [first, second | rest] -> "#{first}_#{second}_and_#{length(rest)}_more"
          end

        descriptions ->
          Enum.join(descriptions, "_")
      end
      # A module name is an atom, which holds at most 255 characters: room is left for the dot, a
      # `Check` prefix and a number that keeps it unique.
      |> identifier(255 - byte_size(Atom.to_string(module)) - 10)
      |> Macro.camelize()

    {name, modules} = unique(state.modules, base, "")
    {Module.concat(module, name), %{state | modules: modules}}
  end

  # Calls a node: a node of the group's own module, or a check of the resource's module.
  defp call({:local, name}), do: quote(do: unquote(name)(var!(authorizer)))

  defp call({:remote, module, name}),
    do: quote(do: unquote(module).unquote(name)(var!(authorizer)))

  defp label({:local, name}), do: to_string(name)
  defp label({:remote, _module, name}), do: to_string(name)

  # One function per node of the expression, named for what it decides. Each returns
  # `{value, authorizer}`, where the value is a boolean or what is left of the node's expression.
  defp node(check, simplify?, state) when is_variable(check) do
    with true <- simplify?,
         {:ok, simplified} when simplified != check <- simplified(check, state.resource) do
      node(simplified, false, state)
    else
      :error -> fallback(check, state)
      _ -> slot(check, state)
    end
  end

  defp node(value, _simplify?, state) when is_boolean(value) do
    define(state, to_string(value), quote(do: {unquote(value), var!(authorizer)}))
  end

  defp node(b(left and right), _simplify?, state) do
    {left, state} = node(left, true, state)
    {right, state} = node(right, true, state)

    define(
      state,
      "#{label(left)}_and_#{label(right)}",
      quote do
        case unquote(call(left)) do
          {false, authorizer} ->
            {false, authorizer}

          {true, var!(authorizer)} ->
            unquote(call(right))

          {left, var!(authorizer)} ->
            case unquote(call(right)) do
              {false, authorizer} -> {false, authorizer}
              {true, authorizer} -> {left, authorizer}
              {right, authorizer} -> {{:and, left, right}, authorizer}
            end
        end
      end
    )
  end

  defp node(b(left or right), _simplify?, state) do
    {left, state} = node(left, true, state)
    {right, state} = node(right, true, state)

    define(
      state,
      "#{label(left)}_or_#{label(right)}",
      quote do
        case unquote(call(left)) do
          {true, authorizer} ->
            {true, authorizer}

          {false, var!(authorizer)} ->
            unquote(call(right))

          {left, var!(authorizer)} ->
            case unquote(call(right)) do
              {true, authorizer} -> {true, authorizer}
              {false, authorizer} -> {left, authorizer}
              {right, authorizer} -> {{:or, left, right}, authorizer}
            end
        end
      end
    )
  end

  defp node(b(not inner), _simplify?, state) do
    {inner, state} = node(inner, true, state)

    define(
      state,
      "not_#{label(inner)}",
      quote do
        case unquote(call(inner)) do
          {value, authorizer} when is_boolean(value) -> {not value, authorizer}
          {inner, authorizer} -> {{:not, inner}, authorizer}
        end
      end
    )
  end

  defp define(state, text, body) do
    {name, names} = unique(state.names, identifier(text), "_")

    function =
      quote do
        defp unquote(String.to_atom(name))(var!(authorizer)), do: unquote(body)
      end

    {{:local, String.to_atom(name)}, %{state | names: names, nodes: [function | state.nodes]}}
  end

  # A check whose module isn't compiled yet is simplified when it runs.
  defp fallback(check, state) do
    define(
      state,
      check_label(check),
      quote(do: Ash.Policy.Policy.fold_check(unquote(Macro.escape(check)), var!(authorizer)))
    )
  end

  # Each check gets a slot, and a function in the resource's module that runs it at most once per
  # request: the first node to need it calls its `strict_check/3` and keeps the result in the slot
  # for the others.
  defp slot(check, state) do
    case state.checks do
      %{^check => {_slot, name}} ->
        {{:remote, state.parent, name}, state}

      checks ->
        slot = map_size(checks)
        {name, check_names} = unique(state.check_names, identifier(check_label(check)), "_")
        name = String.to_atom(name)

        {{:remote, state.parent, name},
         %{state | checks: Map.put(checks, check, {slot, name}), check_names: check_names}}
    end
  end

  defp slot_function({{check_module, check_opts}, {slot, name}}) do
    quote do
      @doc false
      def unquote(name)(authorizer) do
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

  defp unique(taken, base, separator) do
    name =
      Stream.iterate(1, &(&1 + 1))
      |> Stream.map(fn
        1 -> base
        n -> "#{base}#{separator}#{n}"
      end)
      |> Enum.find(&(not MapSet.member?(taken, &1)))

    {name, MapSet.put(taken, name)}
  end

  @reserved ~w(and or not in when fn do end catch rescue after else true false nil)

  defp identifier(text, max_length \\ 60) do
    words =
      text
      |> String.split(~r/[^A-Za-z0-9]+/, trim: true)
      |> Enum.flat_map(&String.split(Macro.underscore(&1), "_", trim: true))

    identifier =
      Enum.reduce_while(words, "", fn
        word, "" ->
          {:cont, binary_part(word, 0, min(byte_size(word), max(max_length, 1)))}

        word, acc when byte_size(acc) + byte_size(word) < min(max_length, 60) ->
          {:cont, acc <> "_" <> word}

        _word, acc ->
          {:halt, acc}
      end)

    cond do
      identifier == "" -> "check"
      identifier =~ ~r/^[0-9]/ -> "check_" <> identifier
      identifier in @reserved -> "check_" <> identifier
      true -> identifier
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
