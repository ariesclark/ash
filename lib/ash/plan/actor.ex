# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Plan.Actor do
  @moduledoc false
  # The actor a planned read is built as. Expressions that ask it for a field
  # (`Ash.Expr.fill_template/2`) are recorded, so the build learns which fields the read uses,
  # and each comparison of an actor field with a resource field gives that actor field its type.

  @derive Inspect
  defstruct values: %{}

  @doc false
  # `field` is a field of the actor, or a path into it (`[:preferences, :nsfw]`).
  def get(%__MODULE__{values: values}, [field]), do: get(%__MODULE__{values: values}, field)

  def get(%__MODULE__{values: values}, path) when is_list(path) do
    Ash.Plan.Policy.record(:fields, path)
    Ash.Expr.get_path(values, path)
  end

  def get(%__MODULE__{values: values}, field) do
    Ash.Plan.Policy.record(:fields, field)
    Map.get(values, field)
  end

  @doc false
  # The type of each actor field `template` compares with a field of `resource`:
  # `%{field => {type, constraints}}`.
  def types(template, resource), do: types(template, resource, %{})

  defp types(
         %Ash.Query.Call{operator?: true, name: name, args: [left, right]} = call,
         resource,
         acc
       )
       when name in [:==, :!=, :in] do
    acc =
      case {ref(left), ref(right)} do
        {{:_actor, field}, %Ash.Query.Ref{} = ref} ->
          put_type(acc, actor(field), ref, resource, name)

        {%Ash.Query.Ref{} = ref, {:_actor, field}} ->
          put_type(acc, actor(field), ref, resource, name)

        {{:_actor, field}, value} when is_boolean(value) and name != :in ->
          Map.put(acc, actor(field), {Ash.Type.Boolean, []})

        {value, {:_actor, field}} when is_boolean(value) and name != :in ->
          Map.put(acc, actor(field), {Ash.Type.Boolean, []})

        {{:_context, path}, %Ash.Query.Ref{} = ref} ->
          put_type(acc, context(path), ref, resource, name)

        {%Ash.Query.Ref{} = ref, {:_context, path}} ->
          put_type(acc, context(path), ref, resource, name)

        _ ->
          acc
      end

    call |> Map.from_struct() |> types(resource, acc)
  end

  defp types(%Ash.Query.Exists{path: path, expr: pairs} = exists, resource, acc)
       when is_list(pairs) do
    acc =
      Enum.reduce(pairs, acc, fn
        {field, {:_actor, actor_field}}, acc when is_atom(field) ->
          put_type(
            acc,
            actor_field,
            %Ash.Query.Ref{attribute: field, relationship_path: path},
            resource,
            :==
          )

        _, acc ->
          acc
      end)

    exists |> Map.from_struct() |> types(resource, acc)
  end

  defp types(%_{} = struct, resource, acc),
    do: struct |> Map.from_struct() |> types(resource, acc)

  defp types(%{} = map, resource, acc),
    do: Enum.reduce(map, acc, fn {_, value}, acc -> types(value, resource, acc) end)

  defp types(list, resource, acc) when is_list(list),
    do: Enum.reduce(list, acc, &types(&1, resource, &2))

  defp types(tuple, resource, acc) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> types(resource, acc)

  defp types(_, _resource, acc), do: acc

  defp context(path), do: {:context, List.wrap(path)}

  defp actor([field]), do: field
  defp actor(field), do: field

  defp ref({:_ref, path, name}) when is_list(path) and is_atom(name),
    do: %Ash.Query.Ref{attribute: name, relationship_path: path}

  defp ref(other), do: other

  defp put_type(
         acc,
         field,
         %Ash.Query.Ref{attribute: attribute, relationship_path: path},
         resource,
         operator
       )
       when is_atom(field) or is_list(field) or elem(field, 0) == :context do
    name = if is_atom(attribute), do: attribute, else: Map.get(attribute, :name)

    with related when not is_nil(related) <- Ash.Resource.Info.related(resource, path || []),
         %{type: type} = found <- Ash.Resource.Info.field(related, name) do
      type =
        case {operator, type} do
          {:in, _} -> {:array, type}
          _ -> type
        end

      Map.put(acc, field, {type, Map.get(found, :constraints) || []})
    else
      _ -> acc
    end
  end

  defp put_type(acc, _field, _ref, _resource, _operator), do: acc
end

defimpl Ash.Scope.ToOpts, for: Ash.Plan.Actor do
  def get_actor(actor), do: {:ok, actor}
  def get_tenant(_actor), do: :error
  def get_context(_actor), do: :error
  def get_tracer(_actor), do: :error
  def get_authorize?(_actor), do: :error
end
