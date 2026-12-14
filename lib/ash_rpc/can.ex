# SPDX-FileCopyrightText: 2025 ash_rpc contributors <https://github.com/ash-project/ash_rpc/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshRpc.Can do
  @moduledoc false

  # `can_actions` without running anything: whether the actor may run each
  # named check's action. Each check is parsed as `validate_action` parses a
  # request, and its subject is what the action would run: a read's query, a
  # create's changeset, a generic action's input, an update's or destroy's
  # changeset for the record its identity names, read as `AshRpc.Validation`
  # reads it. An update or destroy that names no record, or a bulk create
  # given no inputs, asks about the action itself: a changeset for the action
  # and input that runs none of the action's changes, as they work on a record
  # there is none of, checked without pre-flight, so a filter policy, which
  # needs a record, is a maybe rather than a no against an empty one. A bulk
  # entrypoint's check holds when it holds for every input or record.
  #
  # One `Ash.can_do_all/3` answers every check. A check on a record runs the
  # queries its policies need, so it answers as the action would; any other
  # check answers from what it decides without one, a maybe being a yes, as
  # the action checks again when it runs. A record the identity names that is
  # missing, or that the read action hides, is a no. The records the checks
  # name are read in one query per resource, read action, tenant and context,
  # so checks on the same record read it once.

  alias AshRpc.{ClientNames, Context, ErrorBuilder, Pipeline, Request, Runtime, Validation}

  # Answers by check name, or the errors (unformatted) of every check that
  # fails to parse or names a malformed identity, each under its check's name.
  @spec can(Runtime.t(), Context.t(), term(), keyword()) ::
          {:ok, %{String.t() => boolean()}} | {:error, [map()]}
  def can(runtime, %Context{} = ctx, params, opts) do
    case checks(runtime, params) do
      {:ok, checks} ->
        requests =
          Enum.map(checks, fn {name, check} -> {name, request(runtime, ctx, check, opts)} end)

        found = targets(requests)

        parsed =
          Enum.map(requests, fn {name, request} ->
            {name, subjects(runtime, request, found[name])}
          end)

        case for({name, {:error, errors}} <- parsed, error <- errors, do: named(error, name)) do
          [] -> {:ok, answers(parsed, ctx)}
          errors -> {:error, errors}
        end

      {:error, reason} ->
        {:error, errors(runtime, reason, nil)}
    end
  end

  # The checks by name, each a request's params, with the top-level `tenant`
  # where a check names none. Both params are read by their client names.
  defp checks(runtime, %{} = params) when not is_struct(params) do
    checks = param(runtime, params, :checks)

    with %{} when not is_struct(checks) <- checks,
         true <- Enum.all?(checks, fn {name, check} -> is_binary(name) and is_map(check) end) do
      {:ok, Enum.map(checks, fn {name, check} -> {name, tenant(runtime, check, params)} end)}
    else
      _invalid -> {:error, {:invalid_checks_format, checks}}
    end
  end

  defp checks(_runtime, params), do: {:error, {:invalid_request_format, params}}

  defp param(runtime, params, name),
    do:
      Enum.find_value(params, fn {key, value} ->
        if ClientNames.vocabulary(runtime, :params, key) == {:ok, name}, do: value
      end)

  defp tenant(runtime, check, params) do
    case Enum.find(
           params,
           &(ClientNames.vocabulary(runtime, :params, elem(&1, 0)) == {:ok, :tenant})
         ) do
      nil -> check
      {key, tenant} -> Map.put_new(check, key, tenant)
    end
  end

  defp request(runtime, ctx, check, opts) do
    case Pipeline.parse_request(runtime, ctx, check, Keyword.put(opts, :validation_mode?, true)) do
      {:ok, request} ->
        {:ok, request}

      {:error, reason} ->
        {:error, errors(runtime, reason, Pipeline.parse_error_scope(runtime, check, opts))}
    end
  end

  defp subjects(_runtime, {:error, errors}, _found), do: {:error, errors}

  defp subjects(runtime, {:ok, request}, found) do
    case built(request, found, read_opts(request)) do
      {:error, reason} -> {:error, errors(runtime, reason, Pipeline.error_scope(request))}
      ok -> ok
    end
  end

  defp read_opts(%Request{} = r),
    do: [actor: r.actor, tenant: r.tenant, context: r.context, domain: r.entrypoint.domain]

  defp errors(runtime, reason, scope),
    do: runtime |> ErrorBuilder.build_error_response(reason, scope) |> List.wrap()

  # The records each update or destroy check names, by check name:
  # `{:ok, records}` in identity order, `:no` when one is missing or hidden,
  # or `{:error, reason}` for a malformed identity. Checks sharing a reader
  # (resource, read action, domain, actor, tenant and context) are read in
  # one unpaginated query. A record no identity filter names (an
  # `identities: []` entrypoint) is read alone, as `AshRpc.Validation` reads
  # it, and so is each single record of a group that query fails for (a read
  # action that requires pagination refuses it); a bulk check's is then a no.
  defp targets(requests) do
    {alone, shared} =
      requests
      |> Enum.flat_map(fn
        {name, {:ok, %Request{} = r}} -> if targeted?(r), do: [{name, r, filters(r)}], else: []
        _failed -> []
      end)
      |> Enum.split_with(fn {_name, r, filters} -> alone?(r, filters) end)

    shared
    |> Enum.group_by(fn {_name, r, _filters} -> reader(r) end)
    |> Enum.flat_map(fn {_reader, [{_name, r, _filters} | _] = group} -> read(r, group) end)
    |> Map.new()
    |> Map.merge(Map.new(alone, fn {name, r, filters} -> {name, fetched(r, filters)} end))
  end

  defp targeted?(%Request{action: %{type: type}} = r) when type in [:update, :destroy],
    do: not recordless?(r)

  defp targeted?(_request), do: false

  defp recordless?(%Request{identity: nil, entrypoint: %{identities: [_ | _]}}), do: true
  defp recordless?(_request), do: false

  defp filters(%Request{entrypoint: %{bulk?: true}} = r), do: Pipeline.target_filters(r)

  defp filters(%Request{} = r) do
    with {:ok, query} <- Pipeline.target_query(r, read_opts(r)), do: {:ok, [query.filter]}
  end

  defp alone?(_request, {:error, _reason}), do: true
  defp alone?(%Request{entrypoint: %{bulk?: true}}, _filters), do: false
  defp alone?(%Request{}, {:ok, [filter]}), do: is_nil(filter)

  defp reader(%Request{} = r),
    do: {r.resource, r.entrypoint.read_action, r.entrypoint.domain, r.actor, r.tenant, r.context}

  defp read(%Request{} = r, group) do
    filters = Enum.flat_map(group, fn {_name, _r, {:ok, filters}} -> filters end)

    case Pipeline.matched_targets(r, filters, read_opts(r)) do
      {:ok, found} ->
        group
        |> Enum.map_reduce(found, fn {name, _r, {:ok, filters}}, found ->
          {mine, rest} = Enum.split(found, length(filters))
          {{name, if(nil in mine, do: :no, else: {:ok, mine})}, rest}
        end)
        |> elem(0)

      {:error, _reason} ->
        for {name, r, filters} <- group, do: {name, fetched(r, filters)}
    end
  end

  defp fetched(_request, {:error, reason}), do: {:error, reason}
  defp fetched(%Request{entrypoint: %{bulk?: true}}, _filters), do: :no

  defp fetched(%Request{} = r, _filters) do
    case Validation.fetch_target(r, read_opts(r)) do
      {:ok, record} -> {:ok, [record]}
      {:error, {:pipeline, reason}} -> {:error, reason}
      {:error, _missing} -> :no
    end
  end

  defp built(%Request{action: %{type: :read}} = r, _found, opts),
    do: {:ok, [held(Ash.Query.for_read(r.resource, r.action.name, r.input, opts), r)]}

  defp built(
         %Request{action: %{type: :create}, entrypoint: %{bulk?: true}, input: []} = r,
         _found,
         opts
       ),
       do: {:ok, [recordless(r, %{}, opts)]}

  defp built(%Request{action: %{type: :create}, entrypoint: %{bulk?: true}} = r, _found, opts),
    do:
      {:ok,
       Enum.map(r.input, &held(Ash.Changeset.for_create(r.resource, r.action.name, &1, opts), r))}

  defp built(%Request{action: %{type: :create}} = r, _found, opts),
    do: {:ok, [held(Ash.Changeset.for_create(r.resource, r.action.name, r.input, opts), r)]}

  defp built(%Request{action: %{type: :action}} = r, _found, opts),
    do: {:ok, [held(Ash.ActionInput.for_action(r.resource, r.action.name, r.input, opts), r)]}

  defp built(%Request{identity: nil, entrypoint: %{identities: [_ | _]}} = r, _found, opts),
    do: {:ok, [recordless(r, r.input, opts)]}

  defp built(%Request{action: %{type: type}} = r, {:ok, records}, opts),
    do: {:ok, Enum.map(records, &on_record(changeset(type, &1, r, opts), r))}

  defp built(_request, :no, _opts), do: {:ok, [:no]}
  defp built(_request, {:error, reason}, _opts), do: {:error, reason}

  defp changeset(:update, record, r, opts),
    do: Ash.Changeset.for_update(record, r.action.name, r.input, opts)

  defp changeset(:destroy, record, r, opts),
    do: Ash.Changeset.for_destroy(record, r.action.name, r.input, opts)

  defp held(subject, %Request{} = r), do: {subject, domain: r.entrypoint.domain}

  defp on_record(subject, %Request{} = r),
    do: {subject, domain: r.entrypoint.domain, run_queries?: true}

  defp recordless(%Request{} = r, input, opts) do
    action = Ash.Resource.Info.action(r.resource, r.action.name)

    {arguments, attributes} =
      Enum.split_with(input, fn {key, _value} ->
        Enum.any?(action.arguments, &(&1.name == key))
      end)

    changeset =
      r.resource
      |> struct()
      |> Ash.Changeset.new()
      |> Ash.Changeset.set_context(r.context || %{})
      |> Ash.Changeset.prepare_changeset_for_action(action, opts)
      |> Ash.Changeset.set_arguments(Map.new(arguments))
      |> Ash.Changeset.change_attributes(Map.new(attributes))

    {changeset, domain: r.entrypoint.domain, pre_flight?: false}
  end

  defp named(error, name), do: Map.put(error, :path, [name | Map.get(error, :path) || []])

  defp answers(parsed, %Context{} = ctx) do
    results =
      for({_name, {:ok, subjects}} <- parsed, subject <- subjects, subject != :no, do: subject)
      |> Ash.can_do_all(ctx.actor, run_queries?: false)
      |> case do
        {:ok, results} -> results
        {:error, error} -> raise Ash.Error.to_error_class(error)
      end

    {answers, []} =
      Enum.map_reduce(parsed, results, fn {name, {:ok, subjects}}, results ->
        {mine, rest} = Enum.split(results, Enum.count(subjects, &(&1 != :no)))
        {{name, :no not in subjects and false not in mine}, rest}
      end)

    Map.new(answers)
  end
end
