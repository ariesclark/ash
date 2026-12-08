# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Resource.Calculation.Expression do
  @moduledoc false
  use Ash.Resource.Calculation

  def expression(opts, context) do
    expr =
      Ash.Expr.fill_template(
        opts[:expr],
        actor: context.actor,
        tenant: context.tenant,
        args: context.arguments,
        context: context.source_context
      )

    with_type(expr, context.type, context.constraints)
  end

  defp with_type(expr, nil, _constraints), do: expr

  defp with_type(expr, type, constraints) do
    case expr do
      %Ash.Query.Function.Type{arguments: [_, ^type | _]} ->
        expr

      %Ash.Query.Call{name: :type, args: [_, ^type | _]} ->
        expr

      _ ->
        {:ok, expr} = Ash.Query.Function.Type.new([expr, type, constraints || []])
        expr
    end
  end

  @doc false
  # Hydrates the expressions of `resource`'s expression calculations while it compiles (from
  # `Ash.Resource`'s before compile hook), so reads don't hydrate them again: name to
  # `{expression, type, constraints, hydrated}`. Only expressions that read nothing but the
  # resource's own attributes and calculations, since hydrating a relationship path would
  # wait on its destination, which may be compiling and waiting on this resource. Templates
  # stay in, and `hydrated/3` fills them per read. One that fails to hydrate is left out:
  # hydrating it at runtime reports the error, as it always has.
  def hydrate_own_calculations(resource) do
    calculations = Ash.Resource.Info.calculations(resource)

    others =
      MapSet.new(
        Enum.map(Ash.Resource.Info.aggregates(resource), & &1.name) ++
          Enum.map(Ash.Resource.Info.relationships(resource), & &1.name)
      )

    calculation_names = MapSet.new(calculations, & &1.name)

    Enum.reduce(calculations, %{}, fn
      %{name: name, calculation: {__MODULE__, opts}, type: type, constraints: constraints}, acc ->
        with true <- own_fields_only?(opts[:expr], others, calculation_names),
             {:ok, hydrated} <-
               Ash.Filter.hydrate_refs(with_type(opts[:expr], type, constraints), %{
                 resource: resource,
                 public?: false
               }) do
          Map.put(acc, name, {opts[:expr], type, constraints, hydrated})
        else
          _ -> acc
        end

      _, acc ->
        acc
    end)
  end

  # These fill in as refs, which would then need hydrating.
  defp own_fields_only?({:_ref, _, _}, _, _), do: false
  defp own_fields_only?({:_combinations, _}, _, _), do: false
  defp own_fields_only?({:_atomic_ref, _}, _, _), do: false
  defp own_fields_only?(%Ash.Query.Ref{relationship_path: [_ | _]}, _, _), do: false
  defp own_fields_only?(%Ash.Query.Exists{}, _, _), do: false
  defp own_fields_only?(%Ash.Query.Parent{}, _, _), do: false

  defp own_fields_only?(%Ash.Query.Ref{attribute: name}, others, _) when is_atom(name),
    do: not MapSet.member?(others, name)

  defp own_fields_only?(%Ash.Query.Call{relationship_path: [_ | _]}, _, _), do: false

  defp own_fields_only?(%Ash.Query.Call{name: name}, _, _) when name in [:exists, :parent],
    do: false

  # A calculation's arguments are validated as it hydrates; filled in later, they wouldn't be.
  defp own_fields_only?(%Ash.Query.Call{name: name, args: args}, others, calculations) do
    if MapSet.member?(calculations, name) do
      not Ash.Expr.template_references?(args, &template?/1)
    else
      own_fields_only?(args, others, calculations)
    end
  end

  defp own_fields_only?(%_{} = struct, others, calculations),
    do: struct |> Map.from_struct() |> own_fields_only?(others, calculations)

  defp own_fields_only?(map, others, calculations) when is_map(map),
    do: Enum.all?(map, fn {_key, value} -> own_fields_only?(value, others, calculations) end)

  defp own_fields_only?(list, others, calculations) when is_list(list),
    do: Enum.all?(list, &own_fields_only?(&1, others, calculations))

  defp own_fields_only?(tuple, others, calculations) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> own_fields_only?(others, calculations)

  defp own_fields_only?(_, _, _), do: true

  defp template?({:_actor, _}), do: true
  defp template?({:_arg, _}), do: true
  defp template?({:_context, _}), do: true
  defp template?(:_tenant), do: true
  defp template?(_), do: false

  @doc false
  # `calculation`'s expression as hydrated when `resource` compiled, with `fill_opts` filled in:
  # `{:ok, expression}`, `{:error, error}` when a filled value doesn't fit, or `:none` when
  # there is none to use, for the caller to build and hydrate it as before.
  def hydrated(
        resource,
        %Ash.Query.Calculation{
          module: __MODULE__,
          calc_name: name,
          opts: opts,
          type: type,
          constraints: constraints
        },
        fill_opts
      )
      when is_atom(name) and not is_nil(name) do
    source = opts[:expr]

    case resource.__ash_hydrated_calculation__(name) do
      {expression, ^type, ^constraints, hydrated} when expression === source ->
        fill(hydrated, fill_opts)

      _ ->
        :none
    end
  end

  def hydrated(_resource, _calculation, _fill_opts), do: :none

  # Fills templates the way `Ash.Expr.fill_template/2` does, and rebuilds the operators,
  # functions and boolean expressions they were in, as hydrating would have built them from
  # the filled values: casting them, and folding what is now known.
  defp fill(%Ash.Query.BooleanExpression{op: op, left: left, right: right} = expr, opts) do
    rebuild(expr, [left, right], opts, fn [left, right] ->
      {:ok, Ash.Query.BooleanExpression.optimized_new(op, left, right)}
    end)
  end

  defp fill(%Ash.Query.Not{expression: expression} = expr, opts) do
    rebuild(expr, [expression], opts, fn [expression] -> {:ok, Ash.Query.Not.new(expression)} end)
  end

  defp fill(%{__operator__?: true, left: left, right: right} = expr, opts) do
    rebuild(expr, [left, right], opts, fn [left, right] ->
      Ash.Query.Operator.new(expr.__struct__, left, right)
    end)
  end

  defp fill(%{__function__?: true, arguments: arguments} = expr, opts) do
    rebuild(expr, arguments, opts, &Ash.Query.Function.new(expr.__struct__, &1))
  end

  defp fill(expr, opts), do: {:ok, Ash.Expr.fill_template(expr, opts)}

  defp rebuild(expr, children, opts, build) do
    children
    |> Enum.reduce_while({:ok, []}, fn child, {:ok, acc} ->
      case fill(child, opts) do
        {:ok, child} -> {:cont, {:ok, [child | acc]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, filled} ->
        filled = Enum.reverse(filled)
        if filled === children, do: {:ok, expr}, else: build.(filled)

      {:error, error} ->
        {:error, error}
    end
  end

  def calculate([], _, _), do: []

  def calculate([%resource{} | _] = records, opts, context) do
    fill_opts = [
      actor: context.actor,
      tenant: context.tenant,
      args: context.arguments,
      context: context.source_context || %{}
    ]

    expression = Ash.Expr.fill_template(opts[:expr], fill_opts)

    Enum.reduce_while(records, {:ok, []}, fn record, {:ok, values} ->
      case Ash.Filter.hydrate_refs(expression, %{
             resource: resource,
             public?: false,
             eval?: true
           }) do
        {:ok, expression} ->
          # `now()`, `ago()` and the other relative time functions only exist as structs once
          # hydrated, so this second pass is what anchors them to the query's `as_of`.
          expression = Ash.Expr.fill_template(expression, fill_opts)

          case Ash.Expr.eval_hydrated(expression,
                 record: record,
                 resource: resource,
                 actor: context.actor,
                 unknown_on_unknown_refs?: true
               ) do
            {:ok, value} ->
              value = try_cast_stored(value, context.type, context.constraints)
              {:cont, {:ok, [value | values]}}

            :unknown ->
              {:cont, {:ok, [nil | values]}}

            {:error, error} ->
              {:halt, {:error, error}}
          end

        {:error, error} ->
          {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, values} ->
        {:ok, Enum.reverse(values)}

      :unknown ->
        :unknown

      {:error, error} ->
        {:error, error}
    end
  end

  def try_cast_stored(value, nil, _constraints), do: value

  def try_cast_stored(value, type, constraints) do
    case Ash.Type.cast_stored(type, value, constraints || []) do
      {:ok, value} -> value
      _ -> value
    end
  end

  def load(query, opts, context) do
    expr =
      Ash.Expr.fill_template(
        opts[:expr],
        actor: context.actor,
        tenant: context.tenant,
        args: context.arguments,
        context: context.source_context || %{}
      )

    case Ash.Filter.hydrate_refs(expr, %{
           resource: query.resource,
           calculations: query.calculations,
           aggregates: query.aggregates,
           public?: false,
           eval?: true
         }) do
      {:ok, expression} ->
        expression
        |> Ash.Filter.list_refs()
        |> Enum.reduce([], fn
          %{attribute: %Ash.Query.Aggregate{} = agg, relationship_path: relationship_path}, acc ->
            add_at_path(acc, relationship_path, agg)

          %{attribute: %Ash.Query.Calculation{} = calc, relationship_path: relationship_path},
          acc ->
            add_at_path(acc, relationship_path, calc)

          %{attribute: %{name: name}, relationship_path: relationship_path}, acc ->
            add_at_path(acc, relationship_path, name)
        end)
        |> Enum.concat(Ash.Filter.used_aggregates(expression))
        |> Enum.uniq()

      {:error, _} ->
        []
    end
  end

  defp add_at_path(acc, [], value) do
    Enum.uniq([value | acc])
  end

  defp add_at_path(acc, [first | rest], value) do
    Enum.reduce(acc, {acc, false}, fn
      {key, current}, {acc, _found?} when key == first ->
        {[{key, add_at_path(List.wrap(current), rest, value)} | acc], true}

      key, {acc, _found?} when key == first ->
        {[{key, add_at_path([], rest, value)} | acc], true}

      v, {acc, found?} ->
        {[v | acc], found?}
    end)
    |> case do
      {acc, false} ->
        [{first, add_at_path([], rest, value)} | acc]

      {acc, _} ->
        acc
    end
  end
end
