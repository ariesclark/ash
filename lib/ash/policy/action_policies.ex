# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Policy.ActionPolicies do
  @moduledoc false

  # Generates the code that decides the policies of each action: the expression
  # `Ash.Policy.Policy.solve/2` starts from becomes code that folds its checks with the request's
  # facts, in the order the expression gives.
  #
  # Each resource with policies generates this for its own policies, which is what an action is
  # decided by when its domain has none. A domain with policies generates it for its resources,
  # with its policies first, once it has compiled: it already waits for its resources to compile,
  # for their code interfaces, so it is the one that can. A resource it doesn't list, or can't
  # wait for, such as one defined after it in the same file, has its expression built for each
  # request.

  alias Ash.Policy.Policy

  def module(domain_or_resource),
    do: Module.concat([Ash.Generated.Policies, domain_or_resource])

  # A domain's module.
  def __after_compile__(env, _bytecode) do
    domain = env.module

    contents =
      if Ash.Policy.Info.policies(domain) == [] do
        quote do
          @moduledoc false
          def policies?, do: false
        end
      else
        domain
        |> Ash.Domain.Info.resources()
        |> Enum.filter(&(Code.ensure_compiled(&1) == {:module, &1}))
        |> decisions(domain)
        |> then(fn {facts, decisions} ->
          quote do
            @moduledoc false
            def policies?, do: true
            unquote_splicing(facts)
            def action_facts(_resource, _action), do: nil
            unquote_splicing(decisions)
          end
        end)
      end

    Module.create(module(domain), contents, Macro.Env.location(env))
  end

  # A resource's module, for its own policies.
  def generate(resource, env) do
    if Ash.Policy.Authorizer in Ash.Resource.Info.authorizers(resource) do
      {facts, decisions} = decisions([resource], nil)

      Module.create(
        module(resource),
        quote do
          @moduledoc false
          unquote_splicing(facts)
          def action_facts(_resource, _action), do: nil
          unquote_splicing(decisions)
        end,
        Macro.Env.location(env)
      )
    end
  end

  defp decisions(resources, domain) do
    resources
    |> Enum.filter(&(Ash.Policy.Authorizer in Ash.Resource.Info.authorizers(&1)))
    |> Enum.flat_map(fn resource ->
      for action <- Ash.Resource.Info.actions(resource) do
        {expression, facts} = Policy.action_expression(domain, resource, action)

        {quote do
           def action_facts(unquote(resource), unquote(action.name)),
             do: unquote(Macro.escape(facts))
         end,
         quote do
           def decide(unquote(resource), unquote(action.name), var!(authorizer)),
             do: unquote(Ash.Policy.FieldPolicies.fold_code(expression, resource))
         end}
      end
    end)
    |> Enum.unzip()
  end

  @doc false
  # The module that decides the action's policies, and the facts it starts from, if any.
  def decider(domain, resource, action) do
    domain_module = module(domain)

    module = if domain_module.policies?(), do: domain_module, else: module(resource)

    case module.action_facts(resource, action) do
      nil -> nil
      facts -> {module, facts}
    end
  end
end
