# SPDX-FileCopyrightText: 2025 ash_rpc contributors <https://github.com/ash-project/ash_rpc/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshRpc.Validation do
  @moduledoc false

  # `validate_action` without executing anything: builds the action's query,
  # changeset or action input natively and reports its errors the way
  # `run_action` does (`required`, `invalid_attribute`, `invalid_argument`,
  # …): Ash errors through `AshRpc.Errors`, pipeline reasons from the target
  # query (`invalid_identity`, `missing_identity`) through
  # `AshRpc.ErrorBuilder`.
  #
  # Update/destroy targets are read from the query `run_action` runs its bulk
  # action over (`AshRpc.Pipeline.target_query/2`: identity keys by client
  # name, the entrypoint's `identities`, scalar values; for a bulk entrypoint
  # `target_filters/1` and `read_targets/3`) with the entrypoint's
  # `read_action` (primary read when unset), so records hidden by it look
  # missing (`not_found`) and identity errors match `run_action`'s.
  #
  # What it doesn't check, where `run_action` can still fail, is documented on
  # `AshRpc.validate_action/4`.

  alias AshRpc.{ErrorBuilder, Errors, Pipeline, Request}

  # Validates a request parsed with `validation_mode?: true`. Returns the
  # atom-keyed, unformatted result; `AshRpc.validate_action/4` formats it.
  # Exceptions are rescued into errors.
  @spec validate(Request.t()) :: %{success: true} | %{success: false, errors: [map()]}
  def validate(%Request{} = request) do
    opts = [
      actor: request.actor,
      tenant: request.tenant,
      context: request.context,
      domain: request.entrypoint.domain
    ]

    case build(request, opts) do
      {:ok, %{valid?: true}} -> %{success: true}
      {:ok, []} -> %{success: true}
      {:ok, [_ | _] = errors} -> failure(request, errors)
      {:ok, %{errors: errors}} -> failure(request, errors)
      {:error, {:pipeline, reason}} -> pipeline_failure(request, reason)
      {:error, error} -> failure(request, error)
    end
  rescue
    e -> failure(request, e)
  end

  defp build(%Request{action: %{type: :read}} = r, opts),
    do: {:ok, Ash.Query.for_read(r.resource, r.action.name, r.input, opts)}

  # A bulk create's inputs are each built as a create. Every invalid one's
  # errors come back with its index at the head of their path, as
  # `Ash.bulk_create/4` reports them.
  defp build(%Request{action: %{type: :create}, entrypoint: %{bulk?: true}} = r, opts) do
    errors =
      for {input, index} <- Enum.with_index(r.input),
          %{valid?: false, errors: errors} <-
            [Ash.Changeset.for_create(r.resource, r.action.name, input, opts)],
          error <- errors,
          do: Ash.Error.set_path(error, [index])

    {:ok, errors}
  end

  defp build(%Request{action: %{type: :create}} = r, opts),
    do: {:ok, Ash.Changeset.for_create(r.resource, r.action.name, r.input, opts)}

  # A bulk update or destroy builds a changeset for each identity's record.
  # Identity reasons and missing records come back as `run_action` reports
  # them, and each changeset's errors have the identity's index at the head
  # of their path.
  defp build(%Request{action: %{type: type}, entrypoint: %{bulk?: true}} = r, opts)
       when type in [:update, :destroy] do
    with {:ok, filters} <- pipeline(Pipeline.target_filters(r)),
         {:ok, records} <- Pipeline.read_targets(r, filters, opts) do
      errors =
        for {record, index} <- Enum.with_index(records),
            %{valid?: false, errors: errors} <- [changeset(type, record, r, opts)],
            error <- errors,
            do: Ash.Error.set_path(error, [index])

      {:ok, errors}
    end
  end

  defp build(%Request{action: %{type: :update}} = r, opts) do
    with {:ok, record} <- fetch_target(r, opts),
         do: {:ok, Ash.Changeset.for_update(record, r.action.name, r.input, opts)}
  end

  defp build(%Request{action: %{type: :destroy}} = r, opts) do
    with {:ok, record} <- fetch_target(r, opts),
         do: {:ok, Ash.Changeset.for_destroy(record, r.action.name, r.input, opts)}
  end

  defp build(%Request{action: %{type: :action}} = r, opts),
    do: {:ok, Ash.ActionInput.for_action(r.resource, r.action.name, r.input, opts)}

  defp changeset(:update, record, r, opts),
    do: Ash.Changeset.for_update(record, r.action.name, r.input, opts)

  defp changeset(:destroy, record, r, opts),
    do: Ash.Changeset.for_destroy(record, r.action.name, r.input, opts)

  @doc false
  # An update's or destroy's target record, read as `run_action` finds it:
  # `{:error, {:pipeline, reason}}` for an identity reason, `NotFound` for a
  # record that is missing or that the read action hides.
  @spec fetch_target(Request.t(), keyword()) ::
          {:ok, Ash.Resource.record()} | {:error, term()}
  def fetch_target(%Request{} = r, opts) do
    with {:ok, query} <- pipeline(Pipeline.target_query(r, opts)),
         {:ok, %_{} = record} <- Ash.read_one(query, Pipeline.read_opts(r, opts)) do
      {:ok, record}
    else
      {:ok, nil} -> {:error, Ash.Error.Query.NotFound.exception(resource: r.resource)}
      {:error, _} = error -> error
    end
  end

  defp pipeline({:error, reason}), do: {:error, {:pipeline, reason}}
  defp pipeline(ok), do: ok

  defp pipeline_failure(%Request{} = r, reason) do
    errors =
      r.runtime
      |> ErrorBuilder.build_error_response(reason, Pipeline.error_scope(r))
      |> List.wrap()

    %{success: false, errors: errors}
  end

  defp failure(%Request{} = r, errors) do
    %{
      success: false,
      errors:
        Errors.to_errors(
          r.runtime,
          errors,
          r.entrypoint.domain,
          r.resource,
          r.action.name,
          r.context
        )
    }
  end
end
