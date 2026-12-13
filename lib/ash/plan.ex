# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Plan do
  @moduledoc """
  A read whose shape is known ahead of time, compiled into statements its data layer runs with
  only the values that differ between requests.

  `build/2` and `build_action/3` run the read's pipeline with a sentinel actor up to its data
  layer query, then once more per input with only that input changed, and once with each input
  that may be nil as nil. Inputs are the actor's fields, the action's arguments and, for a
  relationship load, the values of its source attribute on the records it is loaded for. A data layer parameter that changes with an input is bound to it;
  one that never changes is a constant.

  Policy checks that depend only on the actor (`c:Ash.Policy.Check.compile_dependencies/1`) are
  forced to each combination of results, one variant each, and evaluated against the actor on
  every run to pick one. Relationship loads that read by their source attribute compile into
  reads of their own, run once for all the records loaded.

  Each piece falls back on its own: a relationship load that can't compile is loaded by the
  read as usual, and a variant that can't compile runs as `Ash.read/2` does. A check whose
  dependencies are unknown, an input whose value changes the statement, or a parameter no input
  explains makes its piece fall back.
  """

  alias Ash.Actions.Read.Relationships
  alias Ash.Plan.{Actor, Capture, Policy}

  defstruct [
    :query,
    :query_for,
    :resource,
    :actor_fields,
    :key_type,
    :opts,
    :facts,
    :variants,
    :fallback,
    :fresh_shape,
    :includes,
    :statements,
    :loaded_shape,
    arguments: [],
    loads: [],
    uncompiled_loads: []
  ]

  @type t :: %__MODULE__{}

  @max_facts 4

  @doc false
  # For a built-in preparation or validation configured in the DSL: `:inputs` unless an option
  # holds a function, which may read anything when it runs.
  def static_options(opts), do: if(holds_function?(opts), do: :unknown, else: :inputs)

  defp holds_function?(value) when is_function(value), do: true
  defp holds_function?(%Regex{}), do: false
  defp holds_function?(%_{} = struct), do: struct |> Map.from_struct() |> holds_function?()
  defp holds_function?(%{} = map), do: Enum.any?(map, &holds_function?/1)
  defp holds_function?(list) when is_list(list), do: Enum.any?(list, &holds_function?/1)

  defp holds_function?(tuple) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> holds_function?()

  defp holds_function?(_), do: false

  @doc """
  The module `Ash.Plans` writes `domain`'s plans to, under `Ash.Generated` so it can't clash
  with the application's own modules.
  """
  def module(domain), do: Module.concat([Ash.Generated, domain, Plans])

  @doc """
  The module that modules a data layer generates while planning are named under: the plans
  module being written, or nil outside `Ash.Plans`.
  """
  def namespace, do: Process.get({__MODULE__, :namespace})

  @doc """
  Defines `module` with `contents`, unless it is already defined: for modules a data layer
  generates while planning, named under `namespace/0`. Inside `recording_modules/1` they are
  only recorded, for the caller to define.
  """
  def define_module(module, contents) do
    case Process.get({__MODULE__, :defined}) do
      nil ->
        if !Code.ensure_loaded?(module),
          do: Module.create(module, contents, Macro.Env.location(__ENV__))

      defined ->
        Process.put({__MODULE__, :defined}, [{module, contents} | defined])
    end

    module
  end

  @doc false
  # Runs `fun`, returning its result and the modules it asked `define_module/2` for.
  def recording_modules(fun) do
    previous = Process.put({__MODULE__, :defined}, [])

    try do
      result = fun.()
      {result, Enum.uniq_by(Process.get({__MODULE__, :defined}), &elem(&1, 0))}
    after
      if previous,
        do: Process.put({__MODULE__, :defined}, previous),
        else: Process.delete({__MODULE__, :defined})
    end
  end

  @doc false
  def with_namespace(namespace, fun) do
    Process.put({__MODULE__, :namespace}, namespace)

    try do
      fun.()
    after
      Process.delete({__MODULE__, :namespace})
    end
  end

  @doc """
  The current time, as expressions such as `now()` and `ago/2` read it. While a planned read
  builds, the build's own clock, which it changes to find the parameters that hold the time:
  those are bound to the clock, and read it again on every run.
  """
  def utc_now do
    case Process.get({__MODULE__, :clock}) do
      nil -> DateTime.utc_now()
      clock -> clock
    end
  end

  @doc """
  Compiles `query`. `opts` are the options every run reads with, as for `Ash.read/2`, without
  `:actor`.

  The actor fields a read uses are found while it builds: every field its expressions ask the
  actor for, typed by the field of the resource it is compared with. A field no comparison
  types makes the read fall back.
  """
  def build(query, opts \\ []) do
    query = Ash.Query.new(query)
    query = %{query | domain: query.domain || Ash.Resource.Info.domain(query.resource)}

    source = {:source, query, Keyword.get(opts, :authorize?, false)}
    {read_query, loads, uncompiled} = compile_loads_with_reasons(query, source, [], opts)

    %{
      do_build({:query, read_query}, query.resource, [], nil, opts, loads)
      | query: query,
        uncompiled_loads: uncompiled
    }
  end

  @doc """
  `compiled`'s query, to read with `Ash.read/2` as `build/2` was given it: with the `opts` it
  was built with, and any actor. A run its variants cover takes the compiled path.
  """
  def query(%__MODULE__{query: %Ash.Query{} = query} = compiled) do
    Ash.Query.put_context(query, :private, %{
      read_plan: %{compiled: compiled, shape: shape(query)}
    })
  end

  @doc """
  Compiles the read action `action` of `resource`, as `Ash.Query.for_read/4` and `Ash.read/2`
  would run it. The action's arguments are bound inputs, like the actor's fields. `opts` are as
  for `build/2`. Pass the result to `Ash.Query.for_read/4` as `plan:`.
  """
  def build_action(resource, action, opts \\ []) do
    action = Ash.Resource.Info.action(resource, action, :read)
    domain = opts[:domain] || Ash.Resource.Info.domain(resource)

    for_read_opts =
      opts
      |> Keyword.take([:authorize?, :tenant, :context])
      |> Keyword.put(:domain, domain)

    arguments =
      Enum.map(action.arguments, fn argument ->
        default = if is_function(argument.default), do: :dynamic, else: {:value, argument.default}

        {argument.name, {argument.type, argument.constraints}, default, argument.allow_nil?}
      end)

    # The loads the action's preparations add, and those `:load` offers, compile as reads of
    # their own, from the action's query as their source: built once here, with the build's
    # actor and placeholder arguments.
    {load, opts} = Keyword.pop(opts, :load, [])
    full = {:action, resource, action.name, for_read_opts, [], load}

    inputs = %{
      actor: %Actor{},
      args: Map.new(arguments, &{elem(&1, 0), placeholder(&1)}),
      context: %{}
    }

    {query, loads} =
      case Capture.prepared(fn -> query_for(full, inputs) end) do
        {:ok, query} ->
          compile_loads(query, {:source, query, Keyword.get(opts, :authorize?, false)}, [], opts)

        :error ->
          {nil, []}
      end

    compiled_loads = if query, do: Enum.map(loads, & &1.relationship.name), else: []
    includes = if load != [], do: includes(resource, load)

    %{
      do_build(
        {:action, resource, action.name, for_read_opts, compiled_loads, load},
        resource,
        [],
        nil,
        opts,
        loads,
        arguments
      )
      | fresh_shape: shape(Ash.Query.new(resource)),
        includes: includes,
        statements: if(includes, do: statements(load, includes)),
        loaded_shape:
          if(load != [], do: loaded_shape(Ash.Query.load(Ash.Query.new(resource), load)))
    }
  end

  # What a `:load` statement asks of each relationship it offers, besides that relationship's own
  # relationships: `%{name => %{own: entries, children: statements}}`, to compare with a
  # planned query's deferred loads without building their queries.
  defp statements(load, includes) do
    Map.new(includes, fn {name, children} ->
      nested = nested_statement(load, name)
      {name, %{own: own_statement(nested, children), children: statements(nested, children)}}
    end)
  end

  defp nested_statement(load, name) do
    Enum.flat_map(List.wrap(load), fn
      ^name -> []
      {^name, nested} -> List.wrap(nested)
      _ -> []
    end)
  end

  defp own_statement(load, includes) do
    load
    |> List.wrap()
    |> Enum.reject(fn
      {name, _} -> Keyword.has_key?(includes, name)
      name -> Keyword.has_key?(includes, name)
    end)
    |> Enum.sort()
  end

  @doc false
  # Called by `Ash.Query.load/3`: on a query whose plan offers includes, plain relationship loads
  # are kept as given, for `planned/2` to match against the plan, and only built into queries
  # when the read runs uncompiled. Returns the query and the loads to build now.
  def defer_loads(
        %{context: %{private: %{read_plan: %{compiled: %{includes: includes}}}}} = query,
        fields,
        []
      )
      when is_list(includes) do
    {deferred, now} =
      fields
      |> List.wrap()
      |> Enum.split_with(fn
        {name, nested} when is_atom(name) and is_list(nested) -> Keyword.has_key?(includes, name)
        name when is_atom(name) -> Keyword.has_key?(includes, name)
        _ -> false
      end)

    if deferred == [] do
      {query, fields}
    else
      plan = query.context.private.read_plan
      plan = Map.update(plan, :deferred_loads, deferred, &(&1 ++ deferred))
      {%{query | context: put_in(query.context, [:private, :read_plan], plan)}, now}
    end
  end

  def defer_loads(query, fields, _opts), do: {query, fields}

  # The relationships a `:load` statement offers, as a tree of names. A planned read runs those
  # its query loads, and the rest of its loads (the ones its preparations add) always.
  defp includes(resource, load) do
    resource
    |> Ash.Query.new()
    |> Ash.Query.load(load)
    |> Map.get(:load)
    |> relationship_tree()
  end

  defp relationship_tree(load) do
    Enum.map(load, fn {name, %Ash.Query{} = query} -> {name, relationship_tree(query.load)} end)
  end

  # What a query reads besides its relationship loads, without the context its calculations and
  # aggregates carry, which holds the actor.
  defp loaded_shape(query) do
    query
    |> shape()
    |> Map.put(:load, [])
    |> Map.update!(:calculations, &without_context/1)
    |> Map.update!(:aggregates, &without_context/1)
  end

  defp without_context(fields),
    do:
      Map.new(fields, fn {name, field} -> {name, Map.delete(Map.from_struct(field), :context)} end)

  # The loads of `loads` a planned query asks for: those `includes` offers only when it loads
  # them, each with the same query apart from its own relationship loads, and the rest always.
  defp requested_loads(loads, includes, requested) do
    offered = Keyword.keys(includes)
    requested_names = Keyword.keys(requested)

    if requested_names -- Enum.map(loads, & &1.relationship.name) != [] do
      :error
    else
      Enum.reduce_while(loads, {:ok, []}, fn load, {:ok, acc} ->
        name = load.relationship.name

        cond do
          name not in offered ->
            {:cont, {:ok, [load | acc]}}

          name not in requested_names ->
            {:cont, {:ok, acc}}

          loaded_shape(requested[name]) != load.loaded_shape ->
            {:halt, :error}

          true ->
            case requested_loads(load.read.loads, includes[name], requested[name].load) do
              {:ok, nested} ->
                {:cont, {:ok, [%{load | read: %{load.read | loads: nested}} | acc]}}

              :error ->
                {:halt, :error}
            end
        end
      end)
      |> case do
        {:ok, loads} -> {:ok, Enum.reverse(loads)}
        :error -> :error
      end
    end
  end

  defp placeholder({_name, type, _default, _allow_nil?}), do: fresh(type, [])

  # The fields of a query that decide what it reads, besides its arguments. A planned query
  # whose own differ from when it was planned runs as usual.
  @shape [
    :filter,
    :sort,
    :distinct,
    :distinct_sort,
    :limit,
    :offset,
    :load,
    :load_through,
    :calculations,
    :aggregates,
    :select,
    :combination_of,
    :tenant,
    :to_tenant,
    :as_of,
    :lock,
    :page,
    :timeout,
    :before_action,
    :after_action,
    :around_transaction,
    :before_transaction,
    :after_transaction,
    :authorize_results
  ]

  defp shape(query), do: Map.take(query, @shape)

  # `Ash.Actions.Read.run/3` options a planned read runs with, and the value each must have. Any other
  # option, or another value, runs the query as usual.
  @plain_opts %{
    actor: :any,
    authorize?: :any,
    domain: :any,
    tracer: :any,
    context: :any,
    scope: :any,
    timeout: nil,
    tenant: nil,
    page: [nil, false],
    stream?: [nil, false],
    return_query?: [nil, false],
    reuse_values?: [nil, false],
    strict?: [nil, false],
    authorize_with: [nil, :filter],
    skip_pagination?: :any,
    not_found_error?: :any,
    load: [nil, []],
    lock: nil,
    data_layer_query?: [nil, false],
    skip_unknown_inputs: :any
  }

  @doc false
  # Called by `Ash.Query.for_read/4` given `plan:`: the plan it reads with, when `query` is as
  # `plans` were compiled for, so its preparations can wait for `planned/2`. `plans` is a
  # planned read, or one per value of `authorize?`.
  def plan(%{} = plans, query, opts) when not is_struct(plans) do
    case Map.fetch(plans, opts[:authorize?] == true) do
      {:ok, compiled} -> plan(compiled, query, opts)
      :error -> :error
    end
  end

  def plan(%__MODULE__{query_for: {:action, resource, action, _, _, _}} = compiled, query, opts) do
    if query.valid? and query.resource == resource and query.action.name == action and
         authorize?(compiled) == (opts[:authorize?] == true) and
         shape(query) == compiled.fresh_shape do
      {:ok, %{compiled: compiled, shape: shape(query), preparations: true}}
    else
      :error
    end
  end

  def plan(_compiled, _query, _opts), do: :error

  defp authorize?(compiled), do: Keyword.get(compiled.opts, :authorize?, false) == true

  @doc false
  # Called by `Ash.Actions.Read` before it reads `query`: `{:ok, planned}` for `run_planned/1`
  # when the query carries a plan with a variant for this run, otherwise `{:unplanned, query}`,
  # with any preparations the plan held back run.
  def planned(query, opts) do
    case query.context[:private][:read_plan] do
      nil ->
        {:unplanned, query}

      %{compiled: compiled} = plan ->
        inputs = %{actor: opts[:actor], args: query.arguments, keys: nil, subject: query}

        with {:ok, loads} <- planned_loads(compiled, plan, query),
             true <- authorize?(compiled) == (opts[:authorize?] == true),
             true <- plain_opts?(opts),
             {:ok, variant, inputs} <- variant_for(compiled, inputs) do
          {:ok, %{compiled: %{compiled | loads: loads}, variant: variant, inputs: inputs}}
        else
          _ -> {:unplanned, unplan(query, plan)}
        end
    end
  end

  @doc false
  # `query` as Ash reads it without its plan.
  def unplanned(query) do
    case query.context[:private][:read_plan] do
      nil -> query
      plan -> unplan(query, plan)
    end
  end

  @doc false
  # Under `config :ash, verify_plans?: true`, `Ash.Actions.Read` also reads every planned query
  # without its plan, and raises here where the two results differ. A test that counts what a
  # read does turns this off for its process with `Process.put(:ash_verify_plans?, false)`.
  def verify!(result, expected, query) do
    result = comparable(result)
    expected = comparable(expected)

    if result != expected do
      raise """
      The plan for #{inspect(query.resource)}.#{query.action.name} read a different result than \
      Ash does without it.

      Planned:

      #{inspect(result, pretty: true, limit: 50)}

      Without the plan:

      #{inspect(expected, pretty: true, limit: 50)}
      """
    end
  end

  defp comparable({:ok, records}) when is_list(records), do: {:ok, comparable(records)}
  defp comparable({:ok, other}), do: {:ok, comparable(other)}

  defp comparable({:error, error}) do
    error = Ash.Error.to_error_class(error)
    {:error, error.__struct__, Enum.map(error.errors, & &1.__struct__)}
  end

  defp comparable(list) when is_list(list), do: Enum.map(list, &comparable/1)

  defp comparable(%struct{__metadata__: metadata} = record) do
    metadata = Map.update(metadata, :selected, nil, &Enum.sort/1)

    fields =
      record
      |> Map.from_struct()
      |> Map.put(:__metadata__, metadata)
      |> comparable()

    {struct, fields}
  end

  defp comparable(%Ash.ForbiddenField{} = value), do: value
  defp comparable(%Ash.NotLoaded{} = value), do: value

  defp comparable(%{} = map) when not is_struct(map),
    do: Map.new(map, fn {key, value} -> {key, comparable(value)} end)

  defp comparable(value), do: value

  # A read built with `:load` takes queries that load part of it, after they were planned.
  defp planned_loads(%__MODULE__{includes: nil} = compiled, plan, query) do
    if shape(query) == plan.shape, do: {:ok, compiled.loads}, else: :error
  end

  defp planned_loads(compiled, %{deferred_loads: deferred}, query) do
    if loaded_shape(query) == compiled.loaded_shape and
         not Enum.any?(query.load, &match?({_, %Ash.Query{}}, &1)),
       do: deferred_loads(compiled.loads, compiled.includes, compiled.statements, deferred),
       else: :error
  end

  defp planned_loads(compiled, _plan, query) do
    if loaded_shape(query) == compiled.loaded_shape,
      do: requested_loads(compiled.loads, compiled.includes, query.load),
      else: :error
  end

  # `requested_loads/3` for loads as given to `Ash.Query.load/2`, compared statement by
  # statement with what the plan was built from.
  defp deferred_loads(loads, includes, statements, requested) do
    requested =
      Enum.map(requested, fn
        {name, nested} -> {name, nested}
        name -> {name, []}
      end)

    requested_names = requested |> Keyword.keys() |> Enum.uniq()

    if requested_names -- Enum.map(loads, & &1.relationship.name) != [] do
      :error
    else
      Enum.reduce_while(loads, {:ok, []}, fn load, {:ok, acc} ->
        name = load.relationship.name

        cond do
          not Keyword.has_key?(includes, name) ->
            {:cont, {:ok, [load | acc]}}

          name not in requested_names ->
            {:cont, {:ok, acc}}

          true ->
            nested = nested_statement(requested, name)
            children = includes[name]
            statement = statements[name]

            with true <- own_statement(nested, children) == statement.own,
                 {:ok, nested_loads} <-
                   deferred_loads(
                     load.read.loads,
                     children,
                     statement.children,
                     Enum.filter(nested, fn
                       {child, _} -> Keyword.has_key?(children, child)
                       child -> Keyword.has_key?(children, child)
                     end)
                   ) do
              {:cont, {:ok, [%{load | read: %{load.read | loads: nested_loads}} | acc]}}
            else
              _ -> {:halt, :error}
            end
        end
      end)
      |> case do
        {:ok, loads} -> {:ok, Enum.reverse(loads)}
        :error -> :error
      end
    end
  end

  defp plain_opts?(opts) do
    Enum.all?(opts, fn {key, value} ->
      case Map.fetch(@plain_opts, key) do
        {:ok, :any} -> true
        {:ok, values} when is_list(values) -> value in values
        {:ok, expected} -> value == expected
        :error -> false
      end
    end)
  end

  defp unplan(query, plan) do
    query = %{query | context: Map.update!(query.context, :private, &Map.delete(&1, :read_plan))}
    query = if plan[:preparations], do: Ash.Query.prepare_for_action(query), else: query

    case plan do
      %{deferred_loads: deferred} -> Ash.Query.load(query, deferred)
      _ -> query
    end
  end

  @doc false
  # Reads what `planned/2` planned, for `Ash.Actions.Read`.
  def run_planned(%{compiled: compiled, variant: variant, inputs: inputs}) do
    with {:ok, records} <- run_variant(variant, compiled.resource, inputs) do
      load(records, compiled.loads, inputs.actor, inputs.subject)
    end
  end

  @doc false
  # Reads a planned load's related records for `source_values`, for `Ash.Actions.Read.Relationships`:
  # with its plan, then its own planned loads.
  def run_load(%{load: load, actor: actor}, source_values, parent) do
    subject = load_subject(load, parent)
    inputs = %{actor: actor, args: %{}, keys: source_values, subject: subject}

    with {:ok, related} <- run_read(load.read, inputs) do
      load(related, load.read.loads, actor, subject)
    end
  end

  @doc false
  # Whether a read of `compiled` as `actor` with `args` has a variant: `:compiled` or
  # `:uncompiled`.
  def path(%__MODULE__{} = compiled, actor, args \\ %{}) do
    case variant_for(compiled, %{actor: actor, args: args, keys: nil, subject: nil}) do
      {:ok, _variant, _inputs} -> :compiled
      :uncompiled -> :uncompiled
    end
  end

  defp run_read(compiled, inputs) do
    case variant_for(compiled, inputs) do
      {:ok, variant, inputs} -> run_variant(variant, compiled.resource, inputs)
      :uncompiled -> uncompiled(compiled, inputs)
    end
  end

  defp variant_for(%__MODULE__{fallback: nil} = compiled, inputs) do
    with {:ok, facts} <- Policy.facts(compiled.facts, authorizer(compiled, inputs)),
         inputs = Map.put(inputs, :facts, facts),
         {:ok, variant} <- Map.fetch!(compiled.variants, []),
         false <- Enum.any?(variant.nil_fallback, &is_nil(input_value(inputs, &1))),
         false <- Enum.any?(variant.params, &actor_path_not_loaded?(inputs.actor, &1)) do
      {:ok, variant, inputs}
    else
      _ -> :uncompiled
    end
  end

  defp variant_for(%__MODULE__{}, _inputs), do: :uncompiled

  # An actor path through something the actor hasn't loaded reads uncompiled, where filling the
  # template raises as it should.
  defp actor_path_not_loaded?(actor, {:actor, [_ | _] = path}) when is_map(actor) do
    path
    |> Enum.drop(-1)
    |> Enum.reduce_while(actor, fn key, value ->
      case value do
        %Ash.NotLoaded{} -> {:halt, :not_loaded}
        %{} -> {:cont, Map.get(value, key)}
        _ -> {:halt, nil}
      end
    end)
    |> then(&(&1 == :not_loaded or match?(%Ash.NotLoaded{}, &1)))
  end

  defp actor_path_not_loaded?(_actor, _input), do: false

  # The authorizer a read's checks see before it reads any data. A load's subject is a query of
  # what it loads, carrying the context of the read it loads for, as the load's own would.
  defp authorizer(compiled, inputs) do
    subject = inputs.subject || %Ash.Query{resource: compiled.resource}

    %Ash.Policy.Authorizer{
      actor: inputs.actor,
      resource: subject.resource,
      action: subject.action,
      domain: subject.domain,
      query: subject,
      subject: subject
    }
  end

  defp load_subject(load, nil), do: load_subject(load, %Ash.Query{context: %{}})

  # As `Ash.Actions.Read.Relationships` makes the related query: the load query's own context,
  # the parent's `shared` context, and where it is accessed from.
  defp load_subject(load, parent) do
    context =
      load.related_query.context
      |> deep_merge(Map.take(parent.context, [:shared]))
      |> Map.put(:accessing_from, %{
        source: load.relationship.source,
        name: load.relationship.name
      })

    %Ash.Query{
      resource: load.relationship.destination,
      domain: load.related_query.domain,
      action: load.related_query.action,
      context: context
    }
  end

  # Loads a planned read's planned loads onto `records` with Ash's own load step, each load's
  # related query given with its plan.
  defp load(records, [], _actor, _subject), do: {:ok, records}

  defp load(records, loads, actor, subject) do
    subject = subject || %Ash.Query{context: %{}}

    load =
      Enum.map(loads, fn load ->
        related_query = load.related_query

        private =
          Map.put(related_query.context[:private] || %{}, :planned_load, %{
            load: load,
            actor: actor
          })

        {load.relationship.name,
         %{related_query | context: Map.put(related_query.context, :private, private)}}
      end)

    Relationships.load(records, %{subject | load: load}, false, false)
  end

  defp uncompiled(compiled, inputs) do
    compiled.query_for
    |> query_for(inputs)
    |> Ash.Actions.Read.run(nil, Keyword.put(compiled.opts, :actor, inputs.actor))
  end

  defp input_value(inputs, {:actor, path}) when is_list(path),
    do: Ash.Expr.get_path(inputs.actor, path)

  defp input_value(inputs, {:actor, field}),
    do: if(inputs.actor, do: Map.get(inputs.actor, field))

  defp input_value(inputs, {:arg, name}), do: Map.get(inputs.args, name)

  defp input_value(inputs, {:context, [:__ash_compiled_facts__, check]}),
    do: Map.fetch!(inputs.facts, check)

  defp input_value(%{subject: %{context: context}}, {:context, path}),
    do: Ash.Expr.get_path(context, path)

  defp input_value(_inputs, {:context, _path}), do: nil
  defp input_value(_inputs, :clock), do: DateTime.utc_now()

  defp run_variant(variant, resource, inputs) do
    params =
      Enum.map(variant.params, fn
        {:constant, value} -> value
        :keys -> inputs.keys
        input -> input_value(inputs, input)
      end)

    finish =
      case variant.finish do
        {:fused, plan} ->
          {:fused,
           plan
           |> skip_forbidden_calculations(:runtime, variant.field_policies, inputs.facts)
           |> Ash.Actions.Read.rebind_fused_actor(inputs.actor)}

        :general ->
          :general
      end

    variant.captured
    |> skip_forbidden_calculations(
      :calculations_at_runtime,
      variant.field_policies,
      inputs.facts
    )
    |> Ash.Actions.Read.rebind_captured_actor(inputs.actor)
    |> Ash.Actions.Read.run_captured(finish, fn ->
      Ash.DataLayer.run_compiled_query(variant.compiled, params, resource)
    end)
  end

  # A field policy the request alone decides is settled by the run's facts before any row is
  # read: a calculation computed after the query for fields it forbids is skipped, where Ash
  # computes it and then hides it.
  defp skip_forbidden_calculations(finish, _key, [], _facts), do: finish

  defp skip_forbidden_calculations(finish, key, field_policies, facts) do
    forbidden =
      for {expression, fields} <- field_policies,
          {:ok, false} == expression |> Policy.bind_facts(facts) |> Ash.Expr.eval(),
          field <- fields,
          do: field

    if forbidden == [] do
      finish
    else
      Map.update!(finish, key, fn calculations ->
        Enum.reject(calculations, &(&1.load in forbidden))
      end)
    end
  end

  # Relationship loads that read by their source attribute become planned reads of their own,
  # and leave the query; the rest stay in it, loaded by the read as usual.
  defp compile_loads(query, source, actor_fields, opts) do
    {query, loads, _uncompiled} = compile_loads_with_reasons(query, source, actor_fields, opts)
    {query, loads}
  end

  # Also each load left in the query, with why it didn't compile: `{name, reason}`.
  defp compile_loads_with_reasons(query, source, actor_fields, opts) do
    Enum.reduce(query.load, {query, [], []}, fn {name, load_query}, {query, loads, uncompiled} ->
      relationship = Ash.Resource.Info.relationship(query.resource, name)

      with {:by_source_attribute, true} <-
             {:by_source_attribute, loads_by_source_attribute?(relationship)},
           {_, related_query} <-
             Relationships.related_query(name, [], load_query, source_query(source, nil)),
           {:lateral, false} <-
             {:lateral, !!related_query.context[:data_layer][:lateral_join_source]},
           %__MODULE__{fallback: nil} = read <-
             build_load(relationship, name, load_query, source, actor_fields, opts) do
        query =
          query
          |> Map.update!(:load, &Keyword.delete(&1, name))
          |> Ash.Query.ensure_selected(relationship.source_attribute)

        load = %{
          relationship: relationship,
          related_query: related_query,
          loaded_shape: loaded_shape(load_query),
          read: read
        }

        {query, loads ++ [load], uncompiled}
      else
        %__MODULE__{fallback: reason} -> {query, loads, uncompiled ++ [{name, reason}]}
        {check, _} -> {query, loads, uncompiled ++ [{name, check}]}
        other -> {query, loads, uncompiled ++ [{name, other}]}
      end
    end)
  end

  defp loads_by_source_attribute?(relationship) do
    relationship.type in [:has_many, :has_one, :belongs_to] and
      is_nil(Map.get(relationship, :manual)) and !Map.get(relationship, :no_attributes?) and
      is_nil(Map.get(relationship, :through))
  end

  # A load's own loads compile the same way, against the load's read as their source.
  defp build_load(relationship, name, load_query, source, actor_fields, opts) do
    {load_query, loads, uncompiled} =
      compile_loads_with_reasons(
        load_query,
        {:related, source, name, load_query},
        actor_fields,
        opts
      )

    query_for = {:load, source, name, load_query, relationship}

    opts =
      opts
      |> Keyword.put(:skip_pagination?, true)
      |> Keyword.put(:authorize_with, relationship.authorize_read_with)

    key_type =
      Ash.Resource.Info.attribute(relationship.source, relationship.source_attribute).type

    %{
      do_build(query_for, relationship.destination, actor_fields, key_type, opts, loads)
      | uncompiled_loads: uncompiled
    }
  end

  # A planned read describes its query as data, so it can be kept as a literal: the query a
  # top-level read runs, or a load's, built for the source values `keys` from the query of
  # what it loads from. `source_query/2` builds that source for an actor.
  defp query_for({:query, query}, inputs),
    do: Ash.Query.set_context(query, Map.get(inputs, :context, %{}))

  # Without the loads that compile separately. While building, a query whose loads differ
  # from the ones it was compiled with (a preparation that loads for some inputs only) makes
  # the read fall back.
  defp query_for({:action, resource, action, for_read_opts, compiled_loads, load}, inputs) do
    query =
      resource
      |> Ash.Query.for_read(
        action,
        inputs.args,
        for_read_opts
        |> Keyword.put(:actor, inputs.actor)
        |> Keyword.update(
          :context,
          Map.get(inputs, :context, %{}),
          &deep_merge(&1, Map.get(inputs, :context, %{}))
        )
      )
      |> Ash.Query.load(load)

    if compiled_loads -- Keyword.keys(query.load) != [],
      do: Policy.record(:unknown, {:loads_changed, compiled_loads})

    Enum.reduce(compiled_loads, query, fn name, query ->
      relationship = Ash.Resource.Info.relationship(resource, name)

      query
      |> Map.update!(:load, &Keyword.delete(&1, name))
      |> Ash.Query.ensure_selected(relationship.source_attribute)
    end)
  end

  defp query_for(
         {:load, source, name, load_query, relationship},
         %{actor: actor, keys: keys} = inputs
       ) do
    source = source_query(source, actor)
    {_, related_query} = Relationships.related_query(name, [], load_query, source)

    related_query
    |> Ash.Query.set_context(Map.get(inputs, :context, %{}))
    |> Relationships.query_for_source_values(relationship, source, keys)
  end

  defp source_query({:source, query, authorize?}, actor),
    do: Ash.Query.set_context(query, %{private: %{actor: actor, authorize?: authorize?}})

  defp source_query({:related, source, name, load_query}, actor) do
    {_, related_query} =
      Relationships.related_query(name, [], load_query, source_query(source, actor))

    related_query
  end

  defp do_build(
         query_for,
         resource,
         actor_fields,
         key_type,
         opts,
         loads,
         arguments \\ [],
         restarts \\ 0
       ) do
    compiled = %__MODULE__{
      query_for: query_for,
      resource: resource,
      actor_fields: actor_fields,
      arguments: arguments,
      key_type: key_type,
      opts: opts,
      loads: loads
    }

    base = %{
      actor:
        Enum.reduce(actor_fields, %{}, fn
          {field, type}, actor when is_atom(field) -> Map.put(actor, field, fresh(type, []))
          {path, type}, actor when is_list(path) -> put_path(actor, path, fresh(type, []))
          _, actor -> actor
        end),
      context:
        Enum.reduce(actor_fields, %{}, fn
          {{:context, path}, type}, context -> put_path(context, path, fresh(type, []))
          _, context -> context
        end),
      args: Map.new(arguments, fn {name, type, _, _} -> {name, fresh(type, [])} end),
      keys: key_type && keys(key_type, 2, []),
      clock: ~U[2001-02-03 04:05:06.789012Z]
    }

    case variants(compiled, base, [], 0) do
      {:ok, facts, variants} ->
        %{compiled | facts: facts, variants: variants}

      {:new_fields, fields} when restarts < @max_facts ->
        do_build(
          query_for,
          resource,
          actor_fields ++ fields,
          key_type,
          opts,
          loads,
          arguments,
          restarts + 1
        )

      {:new_fields, fields} ->
        %{compiled | fallback: {:too_many_actor_fields, fields}}

      {:error, reason} ->
        %{compiled | fallback: reason}
    end
  end

  # Builds the read's statement. Checks that depend only on the request are left as boolean
  # parameters (`Policy.fact_filter/3`), so one statement serves every actor; the checks met
  # are the read's facts, evaluated on every run.
  defp variants(compiled, base, _facts, _restarts) do
    {result, seen} = variant(compiled, base)

    new_fields =
      seen.fields
      |> Kernel.--(Enum.map(compiled.actor_fields, &elem(&1, 0)))

    untyped = Enum.reject(new_fields, &Map.has_key?(seen.types, &1))

    cond do
      seen.unknown != [] ->
        {:error, {:unknown_dependencies, seen.unknown}}

      untyped != [] ->
        {:error, {:untyped_actor_fields, untyped}}

      new_fields != [] ->
        {:new_fields, Enum.map(new_fields, &{&1, Map.fetch!(seen.types, &1)})}

      true ->
        {:ok, bound_facts(result, seen.actor), %{[] => result}}
    end
  end

  # The facts the statement takes as parameters. A fact a policy evaluated without using it
  # (a field policy of a related resource an expression only filters on) changed neither the
  # statement nor its parameters when the build bound each input, so it decides nothing.
  defp bound_facts({:ok, %{params: params}}, facts),
    do: Enum.filter(facts, &({:context, [:__ash_compiled_facts__, &1]} in params))

  defp bound_facts(_result, facts), do: facts

  defp variant(compiled, base) do
    Process.put({__MODULE__, :seen}, %{actor: [], unknown: [], fields: [], types: %{}})

    compile = fn inputs ->
      {result, seen} =
        Policy.building(fn -> compile(compiled.query_for, inputs, compiled) end, inputs[:context])

      Process.put(
        {__MODULE__, :seen},
        Map.merge(Process.get({__MODULE__, :seen}), seen, fn
          :types, a, b -> Map.merge(a, b)
          _, a, b -> a ++ b
        end)
      )

      result
    end

    result =
      with {:ok, built} <- compile.(base),
           {:ok, bindings} <- bind_inputs(compile, compiled, base, built),
           {:ok, nil_fallback} <- nil_fields(compile, compiled, base, built, bindings) do
        finish = Ash.Actions.Read.finish_plan(built.captured)

        {:ok,
         %{
           captured: built.captured,
           finish: finish,
           field_policies:
             if(match?({:fused, %{runtime: []}}, finish),
               do: [],
               else: Ash.Actions.Read.request_decided_field_policies(built.captured)
             ),
           compiled: built.compiled,
           nil_fallback: nil_fallback,
           params:
             built.params
             |> Enum.with_index()
             |> Enum.map(fn {value, index} -> Map.get(bindings, index, {:constant, value}) end)
         }}
      end

    seen = Process.delete({__MODULE__, :seen})

    {result,
     %{
       actor: Enum.uniq(seen.actor),
       unknown: Enum.uniq(seen.unknown),
       fields: Enum.uniq(seen.fields),
       types: seen.types
     }}
  end

  # Each input changed on its own: the parameters that change with it are bound to it. The
  # source values of a relationship load are also changed in number, which must not change the
  # statement.
  defp bind_inputs(compile, compiled, base, built) do
    scalar_changes =
      Enum.map(scalar_inputs(compiled), fn {input, type, _allow_nil?} ->
        before = get_input(base, input)
        after_change = fresh(type, [before])
        {input, put_input(base, input, after_change), before, after_change}
      end)

    key_changes =
      if compiled.key_type do
        for count <- [2, 1, 3] do
          changed = keys(compiled.key_type, count, base.keys)
          {:keys, %{base | keys: changed}, base.keys, changed}
        end
      else
        []
      end

    later = DateTime.add(base.clock, 3_723_456_789, :microsecond)
    clock_change = {:clock, %{base | clock: later}, base.clock, later}

    Enum.reduce_while(scalar_changes ++ [clock_change | key_changes], {:ok, %{}}, fn
      {input, inputs, before, after_change}, {:ok, bindings} ->
        with {:ok, changed} <- compile.(inputs),
             :ok <- same_shape(built, changed, input),
             {:ok, bindings} <-
               bind_changed(built, changed, input, before, after_change, bindings) do
          {:cont, {:ok, bindings}}
        else
          {:error, reason} -> {:halt, {:error, reason}}
        end
    end)
  end

  # Inputs whose being nil changes the statement, or stops the read before any query: a nil
  # value runs the read uncompiled. Elsewhere a nil may only change parameters bound to it. An
  # argument that may not be nil never reaches a compiled run as nil.
  defp nil_fields(compile, compiled, base, built, bindings) do
    compiled
    |> scalar_inputs()
    |> Enum.filter(fn {_input, _type, allow_nil?} -> allow_nil? end)
    |> Enum.reduce_while({:ok, []}, fn {input, _type, _allow_nil?}, {:ok, nil_fallback} ->
      case compile.(put_input(base, input, nil)) do
        {:ok, %{shape: shape} = changed} when shape == built.shape ->
          [built.params, changed.params]
          |> Enum.zip()
          |> Enum.with_index()
          |> Enum.all?(fn
            {{same, same}, _index} -> true
            {{_, nil}, index} -> Map.get(bindings, index) == input
            _ -> false
          end)
          |> if do
            {:cont, {:ok, nil_fallback}}
          else
            {:halt, {:error, {:unexplained_parameter_when_nil, input}}}
          end

        {:ok, _changed} ->
          {:cont, {:ok, [input | nil_fallback]}}

        {:error, {:no_data_layer_query, _result}} ->
          {:cont, {:ok, [input | nil_fallback]}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  # The inputs bound one value at a time: the actor's fields and the action's arguments.
  defp scalar_inputs(compiled) do
    Enum.map(compiled.actor_fields, fn
      {{:context, path}, type} -> {{:context, path}, type, true}
      {field_or_path, type} -> {{:actor, field_or_path}, type, true}
    end) ++
      Enum.map(compiled.arguments, fn {name, type, _default, allow_nil?} ->
        {{:arg, name}, type, allow_nil?}
      end)
  end

  defp get_input(inputs, {:actor, path}) when is_list(path),
    do: Ash.Expr.get_path(inputs.actor, path)

  defp get_input(inputs, {:actor, field}), do: Map.fetch!(inputs.actor, field)
  defp get_input(inputs, {:arg, name}), do: Map.fetch!(inputs.args, name)
  defp get_input(inputs, {:context, path}), do: Ash.Expr.get_path(inputs.context, path)

  defp put_input(inputs, {:actor, path}, value) when is_list(path),
    do: %{inputs | actor: put_path(inputs.actor, path, value)}

  defp put_input(inputs, {:actor, field}, value),
    do: %{inputs | actor: Map.put(inputs.actor, field, value)}

  defp put_input(inputs, {:arg, name}, value),
    do: %{inputs | args: Map.put(inputs.args, name, value)}

  defp put_input(inputs, {:context, path}, value),
    do: %{inputs | context: put_path(inputs.context, path, value)}

  defp put_path(map, [key], value), do: Map.put(map, key, value)

  defp put_path(map, [key | rest], value),
    do: Map.put(map, key, put_path(Map.get(map, key) || %{}, rest, value))

  defp deep_merge(left, right) do
    Map.merge(left, right, fn
      _key, %{} = l, %{} = r when not is_struct(l) and not is_struct(r) -> deep_merge(l, r)
      _key, _l, r -> r
    end)
  end

  defp same_shape(%{shape: shape}, %{shape: shape}, _input), do: :ok
  defp same_shape(_, _, input), do: {:error, {:structural, input}}

  defp bind_changed(built, changed, input, before, after_change, bindings) do
    [built.params, changed.params]
    |> Enum.zip()
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, bindings}, fn
      {{same, same}, _index}, acc ->
        {:cont, acc}

      {{param_before, param_after}, index}, {:ok, bindings} ->
        if same_value?(input, param_before, before) and
             same_value?(input, param_after, after_change) do
          {:cont, {:ok, Map.put(bindings, index, input)}}
        else
          {:halt, {:error, {:unexplained_parameter, index, input}}}
        end
    end)
  end

  # Source values reach the data layer as a set, in any order.
  defp same_value?(:keys, param, keys) when is_list(param),
    do: MapSet.new(param) == MapSet.new(keys)

  defp same_value?(_input, param, value), do: param == value

  # Builds as an actor that records the fields the read asks it for.
  defp compile(query_for, inputs, compiled) do
    previous_clock = Process.put({__MODULE__, :clock}, inputs.clock)

    try do
      do_compile(query_for, inputs, compiled)
    after
      if previous_clock,
        do: Process.put({__MODULE__, :clock}, previous_clock),
        else: Process.delete({__MODULE__, :clock})
    end
  end

  defp do_compile(query_for, inputs, compiled) do
    inputs = %{inputs | actor: %Actor{values: inputs.actor}}
    record_action_filter_types(query_for)
    query = query_for(query_for, inputs)

    with {:ok, captured} <- Capture.build(query, Keyword.put(compiled.opts, :actor, inputs.actor)),
         {:ok, data_layer_compiled, shape, params} <-
           Ash.DataLayer.compile_query(captured.data_layer_query, compiled.resource) do
      {:ok,
       %{
         captured: %{captured | data_layer_query: nil},
         compiled: data_layer_compiled,
         shape: shape,
         params: params
       }}
    end
  end

  # Inputs the action's own filter compares with fields take those fields' types.
  defp record_action_filter_types({:action, resource, action, _, _, _}) do
    case Ash.Resource.Info.action(resource, action) do
      %{filter: filter} when not is_nil(filter) ->
        Policy.record(:types, Actor.types(filter, resource))

      _ ->
        :ok
    end
  end

  defp record_action_filter_types(_query_for), do: :ok

  defp keys(type, count, previous) do
    Enum.reduce(1..count, [], fn _, keys -> keys ++ [fresh(type, previous ++ keys)] end)
  end

  # A value of `type` that casts to itself, not nil, and isn't `taken`: a generated `""`
  # would cast to nil for a string, and so read as a missing input.
  defp fresh({type, constraints}, taken) do
    type = Ash.Type.get_type(type)

    type
    |> Ash.Type.generator(constraints)
    |> Stream.map(fn value ->
      with {:ok, value} when not is_nil(value) <- Ash.Type.cast_input(type, value, constraints),
           {:ok, value} when not is_nil(value) <-
             Ash.Type.apply_constraints(type, value, constraints) do
        value
      else
        _ -> nil
      end
    end)
    |> Stream.reject(&(is_nil(&1) or &1 in taken))
    |> Enum.at(0)
  end

  defp fresh(type, taken), do: fresh({type, []}, taken)
end
