# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Plan.Policy do
  @moduledoc false
  # How a policy behaves while `Ash.Plan` builds a read: each check's declared
  # dependencies (`c:Ash.Policy.Check.compile_dependencies/1`) are recorded, and checks that
  # depend only on the actor take the result the build forces. Outside a build, it is
  # `Ash.Policy.Check.strict_check/4`.

  @key __MODULE__

  @doc false
  def strict_check(check_module, authorizer, opts) do
    case Process.get(@key) do
      nil ->
        Ash.Policy.Check.strict_check(check_module, authorizer.actor, authorizer, opts)

      %{} ->
        check = {check_module, Keyword.delete(opts, :access_type)}

        case Ash.Policy.Check.compile_dependencies(
               check_module,
               Keyword.put_new(opts, :resource, authorizer.resource)
             ) do
          # Left undecided, so the policy becomes a filter on the fact's parameter
          # (`fact_filter/3`), which each run binds to the check's result.
          :request ->
            {:ok, :unknown}

          kind when kind in [:constant, :composed] ->
            Ash.Policy.Check.strict_check(check_module, authorizer.actor, authorizer, opts)

          {:filter, template} ->
            lifted = lift_request_parts(template, fn _ -> true end)
            if bindable?(lifted), do: :ok, else: record(:unknown, check)
            record(:types, Ash.Plan.Actor.types(template, authorizer.resource))
            Ash.Policy.Check.strict_check(check_module, authorizer.actor, authorizer, opts)

          :unknown ->
            record(:unknown, check)
            Ash.Policy.Check.strict_check(check_module, authorizer.actor, authorizer, opts)
        end
    end
  end

  @doc false
  # Runs `fun` as a build, returning its result and the request checks it made facts of, the
  # actor fields its expressions asked for and the types they gave them:
  # `%{actor: [check], unknown: [check], fields: [field], types: %{field => {type, constraints}}}`.
  def building(fun, context \\ nil) do
    previous =
      Process.put(@key, %{actor: [], unknown: [], fields: [], types: [], context: context})

    try do
      result = fun.()
      %{actor: actor, unknown: unknown, fields: fields, types: types} = Process.get(@key)

      {result,
       %{
         actor: Enum.uniq(actor),
         unknown: Enum.uniq(unknown),
         fields: Enum.uniq(fields),
         types: Enum.reduce(types, %{}, &Map.merge/2)
       }}
    after
      if previous, do: Process.put(@key, previous), else: Process.delete(@key)
    end
  end

  @doc false
  def building?, do: Process.get(@key) != nil

  @doc false
  # Replaces each operand of `and`, `or` and `not` in `template` that reads no data but does
  # read the request (the actor or the query's context) with `replace.(operand)`, so it can be
  # bound as a fact rather than written into the statement.
  def lift_request_parts(template, replace) do
    if boolean_operator?(template) do
      map_operands(template, &lift_operand(&1, replace))
    else
      template
    end
  end

  defp lift_operand(operand, replace) do
    if reads_request?(operand) and not Ash.Policy.Check.Expression.reads_data?(operand) do
      replace.(operand)
    else
      lift_request_parts(operand, replace)
    end
  end

  defp boolean_operator?(%Ash.Query.Call{name: name}) when name in [:and, :or, :not], do: true
  defp boolean_operator?(%Ash.Query.BooleanExpression{}), do: true
  defp boolean_operator?(%Ash.Query.Not{}), do: true
  defp boolean_operator?(_), do: false

  defp map_operands(%Ash.Query.Call{args: args} = call, fun),
    do: %{call | args: Enum.map(args, fun)}

  defp map_operands(%Ash.Query.BooleanExpression{left: left, right: right} = expression, fun),
    do: %{expression | left: fun.(left), right: fun.(right)}

  defp map_operands(%Ash.Query.Not{expression: expression} = not_expression, fun),
    do: %{not_expression | expression: fun.(expression)}

  defp reads_request?({:_actor, _}), do: true
  defp reads_request?({:_context, _}), do: true
  defp reads_request?(%_{} = struct), do: struct |> Map.from_struct() |> reads_request?()
  defp reads_request?(%{} = map), do: Enum.any?(map, fn {_, value} -> reads_request?(value) end)
  defp reads_request?(list) when is_list(list), do: Enum.any?(list, &reads_request?/1)

  defp reads_request?(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> reads_request?()

  defp reads_request?(_), do: false

  @doc false
  # Whether the authorizer makes a filter of `check`: a filter check, or, while a read builds,
  # a check that depends only on the request, which becomes a filter on its fact.
  def filter_check?(check_module, opts) do
    Ash.Policy.Check.type(check_module) == :filter or
      (Process.get(@key) != nil and request?(check_module, opts))
  end

  @doc false
  # While a read builds, the filter a request-only check stands for: its fact, a boolean
  # parameter bound on every run to the check's result. Otherwise nil.
  def fact_filter(check_module, opts, authorizer, direction) do
    if Process.get(@key) != nil and request?(check_module, opts) do
      key = fact_key(check_module, Keyword.delete(opts, :access_type), authorizer)
      path = [:__ash_compiled_facts__, key]
      record(:actor, key)
      record(:types, %{{:context, path} => {Ash.Type.Boolean, []}})
      record(:fields, {:context, path})
      value = Ash.Expr.get_path(Process.get(@key).context || authorizer.subject.context, path)
      {:ok, fact} = Ash.Query.Function.Type.new([value, :boolean])
      fact = %{fact | extra: Map.put(fact.extra || %{}, :compiled_fact, key)}

      case direction do
        :positive -> fact
        :negative -> %Ash.Query.Not{expression: fact}
      end
    end
  end

  @doc false
  # `expression` with each fact a build left in it replaced by its value in `facts`.
  def bind_facts(expression, facts) do
    Ash.Filter.map(expression, fn
      %Ash.Query.Function.Type{extra: %{compiled_fact: key}} -> Map.fetch!(facts, key)
      other -> other
    end)
  end

  @doc false
  # While a read builds, whether a field policy's calculation depends on facts, so it is left
  # to the data layer, where each fact is a parameter, rather than decided once for the build.
  def fact_dependent?(%{name: {:__ash_fields_are_visible__, _}}, expression),
    do: Process.get(@key) != nil and not is_boolean(expression)

  def fact_dependent?(_calculation, _expression), do: false

  # A fact is evaluated against the authorizer of the read whose policies hold its check: this
  # read's, or another's, as `can_read` and aggregates authorize related reads. Its key names
  # that read.
  defp fact_key(check_module, opts, authorizer) do
    case Ash.Policy.Check.CanRead.authorizing() do
      nil -> {check_module, opts, {authorizer.resource, authorizer.action.name}}
      related_read -> {check_module, opts, related_read}
    end
  end

  defp request?(check_module, opts),
    do: Ash.Policy.Check.compile_dependencies(check_module, opts) == :request

  @doc false
  # Evaluates a read's facts with `authorizer` as the read's own would be before it reads any
  # data: `{:ok, %{check => result}}`, or `:error` when a check refuses the read, which then
  # runs uncompiled, to refuse it as usual.
  def facts(checks, authorizer) do
    checks
    |> Enum.reduce_while({:ok, %{}, %{}}, fn check, {:ok, results, authorizers} ->
      {check_module, opts, related_read} = check

      {check_authorizer, authorizers} =
        authorizer_for(authorizer, related_read, authorizers)

      case Ash.Policy.Check.strict_check(
             check_module,
             check_authorizer.actor,
             check_authorizer,
             opts
           ) do
        {:ok, value} when is_boolean(value) ->
          {:cont, {:ok, Map.put(results, check, value), authorizers}}

        _ ->
          {:halt, :error}
      end
    end)
    |> case do
      {:ok, results, _authorizers} -> {:ok, results}
      :error -> :error
    end
  end

  defp authorizer_for(
         %{resource: resource, action: %{name: name}} = authorizer,
         {resource, name},
         authorizers
       ),
       do: {authorizer, authorizers}

  defp authorizer_for(authorizer, related_read, authorizers) do
    case Map.fetch(authorizers, related_read) do
      {:ok, related} ->
        {related, authorizers}

      :error ->
        related = related_authorizer(authorizer, related_read)
        {related, Map.put(authorizers, related_read, related)}
    end
  end

  # The authorizer `can_read` authorizes its related read with: that read's query, built as
  # `Ash.Policy.Check.CanRead` builds it.
  defp related_authorizer(authorizer, {resource, action_name}) do
    domain = Ash.Resource.Info.domain(resource) || authorizer.domain

    query =
      Ash.Query.for_read(resource, action_name, %{},
        actor: authorizer.actor,
        tenant: authorizer.subject && Map.get(authorizer.subject, :tenant),
        domain: domain,
        context:
          Map.take((authorizer.subject && authorizer.subject.context) || %{}, [:shared, :private])
      )

    %{
      authorizer
      | resource: resource,
        action: query.action,
        domain: domain,
        query: query,
        subject: query
    }
  end

  @doc false
  # Records each preparation and validation `Ash.Query` runs for a read whose effect depends on
  # more than its inputs, so the build falls back; a `where` condition counts as a validation.
  # Whether a build is running.
  def preparations(entries) do
    if Process.get(@key) do
      for entry <- entries,
          {kind, {module, opts}} <- dependencies(entry),
          declared(module, opts) != :inputs,
          do: record(:unknown, {kind, module})

      true
    else
      false
    end
  end

  defp dependencies(%{preparation: preparation} = entry),
    do: [{:preparation, preparation} | where(entry)]

  defp dependencies(%{validation: validation} = entry),
    do: [{:validation, validation} | where(entry)]

  defp where(entry), do: Enum.map(Map.get(entry, :where) || [], &{:validation, &1})

  defp declared(module, opts) do
    if Code.ensure_loaded?(module) and function_exported?(module, :compile_dependencies, 1),
      do: module.compile_dependencies(opts),
      else: :unknown
  end

  @doc false
  # Records `value` under `kind` while a build runs; does nothing otherwise.
  def record(kind, value) do
    case Process.get(@key) do
      nil -> :ok
      build -> Process.put(@key, Map.update!(build, kind, &[value | &1]))
    end
  end

  # An actor value may only reach the filter compared with a field, or tested for nil, so it
  # becomes a data layer parameter and never decides the filter's shape by its value.
  defp bindable?(%Ash.Query.Call{operator?: true, name: name, args: [left, right]})
       when name in [:==, :!=, :in] do
    (actor_field?(left) and field?(right)) or (field?(left) and actor_field?(right)) or
      (bindable?(left) and bindable?(right))
  end

  defp bindable?(%Ash.Query.Call{name: :is_nil, args: [arg]}) do
    actor_field?(arg) or bindable?(arg)
  end

  defp bindable?({:_actor, _}), do: false

  # `exists(path, field: ^actor(:id))`: each pair compares a field of the related record.
  defp bindable?({field, {:_actor, _} = actor}) when is_atom(field), do: actor_field?(actor)
  defp bindable?(%_{} = struct), do: struct |> Map.from_struct() |> bindable?()
  defp bindable?(%{} = map), do: Enum.all?(map, fn {_, value} -> bindable?(value) end)
  defp bindable?(list) when is_list(list), do: Enum.all?(list, &bindable?/1)
  defp bindable?(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> bindable?()
  defp bindable?(_), do: true

  defp actor_field?({:_actor, [_ | _] = path}), do: Enum.all?(path, &is_atom/1)
  defp actor_field?({:_actor, field}), do: is_atom(field) and field != :_primary_key
  defp actor_field?(_), do: false

  defp field?(%Ash.Query.Ref{}), do: true
  defp field?({:_ref, path, name}) when is_list(path) and is_atom(name), do: true
  defp field?(_), do: false
end
