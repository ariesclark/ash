# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Plans do
  @moduledoc """
  Plans a domain's reads once the domain has compiled, into `Ash.Plan.module/1`.

  Each code interface for a read action (except those with `get_by` or `get_by_identity`), on
  a resource whose data layer can run planned queries, is planned with
  `Ash.Plan.build_action/3`: authorized, and also unauthorized when the interface's default
  options say `authorize?: false`. Calling the interface with only an actor, `authorize?`,
  `not_found_error?` and the action's arguments then reads with `plan:` (see
  `Ash.Query.for_read/4`), which returns the same results. Any other call, and any read or part
  of one that can't be planned, runs as usual.

  Other libraries that read on a domain's behalf can add their reads with
  `config :ash, :plan_sources, [SomeLibrary.Plans]`: each module's `plans(domain)` returns
  `{key, resource, action, opts}` for each read, `opts` as for `Ash.Plan.build_action/3`, and
  the domain's plans module's `plan(key)` returns its plans.

  Planning runs the reads' resources, checks, preparations and data layer, so Elixir recompiles
  the plans whenever any of them changes. Resources defined after their domain in the same file
  aren't planned: they don't exist yet when the domain has compiled.
  """

  @doc false
  def __after_compile__(env, _binary) do
    module = Ash.Plan.module(env.module)

    {body, modules} = body(env.module, module)

    for {name, contents} <- modules,
        !Code.ensure_loaded?(name),
        do: Module.create(name, contents, Macro.Env.location(env))

    Module.create(module, body, Macro.Env.location(env))
  end

  defp body(domain, module) do
    sources = Application.get_env(:ash, :plan_sources, [])

    reads =
      for {{resource, action}, modes} <- reads(domain),
          authorize? <- modes,
          do: {{:read, resource, action}, authorize?, resource, action, [authorize?: authorize?]}

    sourced =
      for source <- sources,
          # a source from a later dependency, as for domains in the dependencies it builds on
          Code.ensure_compiled(source) == {:module, source},
          {key, resource, action, opts} <- source.plans(domain),
          plannable?(resource),
          do: {{:plan, key}, Keyword.get(opts, :authorize?, false), resource, action, opts}

    built = build_all(reads ++ sourced, domain, module)

    plans =
      for {{key, authorize?}, {plan, _modules}} <- built, plan != nil, reduce: %{} do
        acc -> Map.update(acc, key, %{authorize? => plan}, &Map.put(&1, authorize?, plan))
      end

    clauses =
      for {{:read, resource, action}, plans} <- plans do
        quote do
          def read(unquote(resource), unquote(action)), do: {:ok, unquote(Macro.escape(plans))}
        end
      end

    source_clauses =
      for {{:plan, key}, plans} <- plans do
        quote do
          def plan(unquote(Macro.escape(key))), do: {:ok, unquote(Macro.escape(plans))}
        end
      end

    body =
      quote do
        @moduledoc false

        @doc false
        unquote_splicing(clauses)
        def read(_resource, _action), do: :error

        @doc false
        unquote_splicing(source_clauses)
        def plan(_key), do: :error
      end

    modules =
      for {_, {plan, modules}} <- built, plan != nil, module <- modules, uniq: true, do: module

    {body, modules}
  end

  # Plans the reads in parallel, in processes that load and wait for modules as the compiler's
  # own do (`Kernel.ParallelCompiler.pmap/2`). Outside a compiler, one at a time.
  defp build_all(jobs, domain, namespace) do
    build = fn {key, authorize?, resource, action, opts} ->
      {{key, authorize?}, build(resource, action, Keyword.put(opts, :domain, domain), namespace)}
    end

    # `pmap/2` with no jobs still waits on the compiler, which reports a deadlock when nothing
    # else is compiling.
    if jobs == [] or :erlang.get(:elixir_compiler_info) == :undefined,
      do: Map.new(jobs, build),
      else: jobs |> Kernel.ParallelCompiler.pmap(build) |> Map.new()
  end

  # A read that raises while it builds is reported and left out, and runs as usual.
  defp build(resource, action, opts, namespace) do
    resource |> record(action, opts, namespace) |> checked(resource, action)
  rescue
    error ->
      IO.warn(
        "Could not plan #{inspect(resource)}.#{action}, which runs as usual: " <>
          Exception.format(:error, error, __STACKTRACE__),
        []
      )

      {nil, []}
  end

  defp checked({plan, modules}, resource, action) do
    case runtime_term(plan) do
      nil ->
        {plan, modules}

      term ->
        IO.warn(
          "Could not plan #{inspect(resource)}.#{action}, which runs as usual: " <>
            "its plan holds #{inspect(term)}, which only exists while compiling",
          []
        )

        {nil, []}
    end
  end

  defp record(resource, action, opts, namespace) do
    Ash.Plan.with_namespace(namespace, fn ->
      Ash.Plan.recording_modules(fn -> Ash.Plan.build_action(resource, action, opts) end)
    end)
  end

  defp reads(domain) do
    Ash.Domain.Info.resource_references(domain)
    |> Enum.filter(&plannable?(&1.resource))
    |> Enum.flat_map(fn reference ->
      interfaces =
        Ash.Resource.Info.interfaces(reference.resource) ++
          Enum.filter(reference.definitions, &match?(%Ash.Resource.Interface{}, &1))

      Enum.map(interfaces, &{reference.resource, &1})
    end)
    |> Enum.filter(fn {resource, interface} ->
      action = Ash.Resource.Info.action(resource, interface.action || interface.name)
      action && action.type == :read && !interface.get_by && !interface.get_by_identity
    end)
    |> Enum.flat_map(fn {resource, interface} ->
      action = Ash.Resource.Info.action(resource, interface.action || interface.name)

      unauthorized =
        if is_list(interface.default_options) and
             interface.default_options[:authorize?] == false,
           do: [false],
           else: []

      for authorize? <- [true | unauthorized], do: {{resource, action.name}, authorize?}
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {read, modes} -> {read, Enum.uniq(modes)} end)
  end

  # Only a data layer that can run planned queries gets plans. A resource defined after its
  # domain in the same file doesn't exist yet when the domain has compiled, so it runs as usual.
  defp plannable?(resource) do
    Code.ensure_compiled(resource) == {:module, resource} and
      data_layer_plans?(Ash.DataLayer.data_layer(resource))
  end

  defp data_layer_plans?(data_layer) do
    Code.ensure_loaded?(data_layer) and function_exported?(data_layer, :compile_query, 2)
  end

  # A pid, port or reference in a plan names something of the compiler's own VM.
  defp runtime_term(term) when is_pid(term) or is_port(term) or is_reference(term), do: term
  defp runtime_term(term) when is_list(term), do: Enum.find_value(term, &runtime_term/1)

  defp runtime_term(term) when is_tuple(term),
    do: term |> Tuple.to_list() |> runtime_term()

  defp runtime_term(term) when is_map(term),
    do: term |> Map.to_list() |> runtime_term()

  defp runtime_term(_term), do: nil
end
