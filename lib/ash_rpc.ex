# SPDX-FileCopyrightText: 2025 ash_rpc contributors <https://github.com/ash-project/ash_rpc/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshRpc do
  @moduledoc """
  Client-agnostic RPC runtime for Ash.

  An extension builds an `Ash.Info.Manifest`, decorates it with
  `AshRpc.Manifest.Decorator.decorate/3` (driven by its `AshRpc.MappingSource`)
  and names it in an `AshRpc.Profile`. Its endpoint then calls this module with
  that profile:

    * `run_action/4` runs the action a wire request names.
    * `validate_action/4` checks a wire request without running the action.
    * `can_actions/4` answers, for named checks in one request, whether the
      actor may run each one's action, running none.
    * `parse_action/4` checks only the request's shape (the stage
      `run_action/4` runs first), for tests and tooling.
    * `error_response/3` and `failure_response/3` build the same failure
      response for errors raised outside a request, for example in the
      endpoint's own auth step.

  `AshRpc.Plug` and `AshRpc.Channel` call `run_action/4`,
  `validate_action/4` and `can_actions/4` for Plug and Phoenix channel
  endpoints.

  Every function returns a map, never a tuple, with keys cased by the
  manifest's output formatter.
  """

  require Logger

  alias AshRpc.{Can, Context, FieldFormatter, Pipeline, Runtime, Validation}

  @typedoc """
  Where the actor, tenant and Ash context come from: a `Plug.Conn`, a
  `Phoenix.Socket` or an `AshRpc.Context` (see `AshRpc.Context.from_source/1`).
  """
  @type source :: Plug.Conn.t() | Phoenix.Socket.t() | Context.t()

  @typedoc """
  Options: `:manifest` replaces the profile's manifest, and `:entrypoint` runs
  that entrypoint instead of the one the `action` param names (see
  `run_action/4`).
  """
  @type opts :: [manifest: Ash.Info.Manifest.t(), entrypoint: AshRpc.Entrypoint.t()]

  @typedoc false
  @type handled :: {:ok, map()} | {:raised, map(), Exception.t(), Exception.stacktrace()}

  @doc """
  Runs the action that `params` names and returns the response map.

  `params` is the decoded request, with top-level keys under the output
  formatter's client names: `action`, `input`, `fields`, `identity`, `getBy`,
  `filter`, `sort`, `page`, `tenant` and `metadataFields` (under
  `:camel_case`). A `tenant` param overrides the tenant from `source`.

  Options:

    * `:manifest` - a decorated manifest to use instead of `profile.manifest()`.
    * `:entrypoint` - an `AshRpc.Entrypoint` to run instead of the one the
      `action` param names. It isn't decorated, so decoration's checks don't
      apply to it: a malformed `load_restrictions` reads as no restriction.
      Its resource and action must be in the manifest.

  Returns one of:

    * `%{"success" => true, "data" => data}`. With action metadata, a
      create, update or destroy also has a top-level `"metadata"` key, and a
      read merges it into each record.
    * `%{"success" => false, "errors" => errors}`. Each error is a map of
      `type`, `message`, `shortMessage`, `vars`, `fields` and `path` (under
      `:camel_case`), sometimes with `details` or `errorId`.

  An exception raised while handling the request is logged with its
  stacktrace and returned as a failure, handled without a domain or Ash
  context (`error_handler(nil)`, `show_raised_errors?(nil)`, context `%{}`).
  An exception that isn't an Ash error becomes `internal_error`, with an
  `errorId` it is also logged under; with `show_raised_errors?(nil)` `true`
  it is `unknown_error` instead, and its message is shown. When the
  profile's `rescue_exceptions?/0` is `false`, it propagates instead,
  unlogged.

  Raises `ArgumentError` when the manifest has no `custom.ash_rpc`
  decoration, and lets an exception from `profile.manifest()` through. Neither
  is logged or rescued. `profile.manifest()` is called once per request,
  failures included.

      AshRpc.run_action(
        MyApp.RpcProfile,
        %AshRpc.Context{actor: current_user, tenant: "org_1"},
        %{"action" => "list_posts", "fields" => ["id", "title"]}
      )
      #=> %{"success" => true, "data" => [%{"id" => "…", "title" => "Hello"}]}
  """
  @spec run_action(module(), source(), map(), opts()) :: map()
  def run_action(profile, source, params, opts \\ []),
    do: profile |> handle_run(source, params, opts) |> logged()

  @doc false
  # `run_action/4` without logging: `{:ok, response}`, or
  # `{:raised, response, exception, stacktrace}` for a rescued exception, so
  # `AshRpc.Plug` can send the response and reraise.
  @spec handle_run(module(), source(), map(), opts()) :: handled()
  def handle_run(profile, source, params, opts) do
    runtime = Runtime.new(profile, opts)

    rescuing(runtime, fn ->
      case Pipeline.parse_request(runtime, Context.from_source(source), params, opts) do
        {:ok, request} ->
          with {:ok, ash_result} <- Pipeline.execute_ash_action(request),
               {:ok, processed} <- Pipeline.process_result(ash_result, request) do
            Pipeline.format_output(%{success: true, data: processed}, request)
          else
            {:error, reason} ->
              Pipeline.error_response(runtime, reason, Pipeline.error_scope(request))
          end

        {:error, reason} ->
          parse_error_response(runtime, reason, params, opts)
      end
    end)
  end

  @doc """
  Checks the request in `params` without running its action, and returns the
  response map.

  Takes the same `source`, `params` and options as `run_action/4`, and raises
  the same `ArgumentError`. It builds the action's query, changeset or action
  input and reports its errors as `run_action/4` would (`required`,
  `invalid_attribute`, `invalid_argument`, …). An update or destroy reads its
  target record the way `run_action/4` finds it (the identity, the
  entrypoint's `read_action`), so a record that read hides is `not_found`.

  Returns `%{"success" => true}`, with no `data`, or
  `%{"success" => false, "errors" => errors}`.

  It can succeed where `run_action/4` fails:

    * Atomic validations on an update or destroy only run when the action runs.
    * Errors inside a `filter` or `sort` value, top level or in a
      relationship's query options, aren't reported: ash_rpc only adds them to
      the query `run_action/4` runs, and Ash's own filter, load and page
      checks only run then.
    * `fields` is optional. Without it (or with `[]`) field selection is
      skipped, so a read or typed generic action that `run_action/4` rejects
      for a missing `fields` validates.

  Both report the errors in the request itself (field selection when `fields`
  is sent, `getBy`, `input` keys, the `tenant` param) and identity errors.

      AshRpc.validate_action(
        MyApp.RpcProfile,
        %AshRpc.Context{actor: current_user},
        %{"action" => "create_post", "input" => %{"title" => "Hello"}}
      )
      #=> %{"success" => true}
  """
  @spec validate_action(module(), source(), map(), opts()) :: map()
  def validate_action(profile, source, params, opts \\ []),
    do: profile |> handle_validate(source, params, opts) |> logged()

  @doc false
  # `validate_action/4` without logging, as `handle_run/4`.
  @spec handle_validate(module(), source(), map(), opts()) :: handled()
  def handle_validate(profile, source, params, opts) do
    runtime = Runtime.new(profile, opts)
    opts = Keyword.put(opts, :validation_mode?, true)

    rescuing(runtime, fn ->
      case Pipeline.parse_request(runtime, Context.from_source(source), params, opts) do
        {:ok, request} ->
          request |> Validation.validate() |> Pipeline.format_output(request)

        {:error, reason} ->
          parse_error_response(runtime, reason, params, opts)
      end
    end)
  end

  @doc """
  Answers whether the actor may run each of the named checks' actions,
  running none, and returns the response map.

  Takes the same `source` and options as `run_action/4`. `params` holds
  `checks`, a map from a name the client picks to a check: the params of the
  request it asks about (`action`, and as it needs `identity` and `input`).
  A `tenant` param applies to every check, as it does to `run_action/4`'s
  request; a check names none of its own.

  Each check is answered from the action's own policies, by one
  `Ash.can_do_all/3` over what each action would run: a read's query, a
  create's changeset, a generic action's input, an update's or destroy's
  changeset for the record its `identity` names. An update or destroy given
  no `identity` asks about the action itself, so a policy that needs a
  record, such as a filter on the record's fields, doesn't refuse it. `input`
  can be partial: required inputs aren't checked, only what the policies read.
  A `bulk?` entrypoint's check holds when it holds for every input or record.

  A check on a record runs the queries its policies need, so it answers as
  the action would. Any other check runs none, so a policy that needs one is
  undecided, and undecided is a yes: the action checks again when it runs.
  An `identity` whose record is missing, or that the entrypoint's
  `read_action` hides, is a no.

  Returns `%{"success" => true, "data" => %{name => boolean}}`, or
  `%{"success" => false, "errors" => errors}` when a check is malformed (the
  errors `validate_action/4` reports for its request shape and identity, with
  the check's name at the head of their `path`), or when `checks` isn't a map
  of maps (`invalid_checks`).

      AshRpc.can_actions(
        MyApp.RpcProfile,
        %AshRpc.Context{actor: current_user},
        %{
          "checks" => %{
            "edit" => %{"action" => "update_post", "identity" => post_id},
            "publish" => %{"action" => "publish_post"}
          }
        }
      )
      #=> %{"success" => true, "data" => %{"edit" => true, "publish" => false}}
  """
  @spec can_actions(module(), source(), map(), opts()) :: map()
  def can_actions(profile, source, params, opts \\ []),
    do: profile |> handle_can(source, params, opts) |> logged()

  @doc false
  # `can_actions/4` without logging, as `handle_run/4`.
  @spec handle_can(module(), source(), map(), opts()) :: handled()
  def handle_can(profile, source, params, opts) do
    runtime = Runtime.new(profile, opts)
    formatter = runtime.output_formatter

    rescuing(runtime, fn ->
      case Can.can(runtime, Context.from_source(source), params, opts) do
        {:ok, answers} ->
          %{
            FieldFormatter.format_field_name("success", formatter) => true,
            FieldFormatter.format_field_name("data", formatter) => answers
          }

        {:error, errors} ->
          Pipeline.format_response(runtime, %{success: false, errors: errors})
      end
    end)
  end

  @doc """
  Checks the shape of the request in `params`, the first stage of
  `run_action/4`, and returns the response map. Nothing is built or run.

  Takes the same `source`, `params` and options as `run_action/4`, and raises
  the same `ArgumentError`. It resolves the entrypoint and reports the errors
  in the request itself exactly as `run_action/4` reports them: the `action`
  name, the param types, the `tenant` param, `input` keys (not their values),
  `fields` (required where `run_action/4` requires it, unlike
  `validate_action/4`), `page`, `getBy`, `identity` and `metadataFields`,
  and whether `filter` and `sort` are allowed at all.

  Returns `%{"success" => true}`, with no `data`, or the failure response
  `run_action/4` returns for the same request. A success means the request
  gets past that stage; `run_action/4` can still fail, on input values
  (which `validate_action/4` checks), on what is inside a `filter` or `sort`
  value (an unknown or unsortable name, a bad filter value: those become
  errors on the Ash query, as in `validate_action/4`), on authorization or on
  data.

  Meant for checking that a client's request shapes agree with the runtime,
  for example that each field selection a generated client allows is
  accepted:

      AshRpc.parse_action(MyApp.RpcProfile, %AshRpc.Context{}, %{
        "action" => "list_posts",
        "fields" => ["id", "noSuchField"]
      })
      #=> %{"success" => false, "errors" => [%{"type" => "unknown_field", …}]}
  """
  @spec parse_action(module(), source(), term(), opts()) :: map()
  def parse_action(profile, source, params, opts \\ []) do
    runtime = Runtime.new(profile, opts)

    runtime
    |> rescuing(fn ->
      case Pipeline.parse_request(runtime, Context.from_source(source), params, opts) do
        {:ok, request} -> Pipeline.format_output(%{success: true}, request)
        {:error, reason} -> parse_error_response(runtime, reason, params, opts)
      end
    end)
    |> logged()
  end

  @doc """
  The failure response `run_action/4` would send for `reason`: an exception,
  an Ash error, a list of them, or a pipeline reason (the error types it
  becomes are listed in `AshRpc.ErrorBuilder`).

  It is handled without a domain or Ash context (`error_handler(nil)`,
  `show_raised_errors?(nil)`, context `%{}`). Takes the `:manifest` option.

      AshRpc.error_response(MyApp.RpcProfile, Ash.Error.Query.NotFound.exception([]))
      #=> %{"success" => false, "errors" => [%{"type" => "not_found", …}]}
  """
  @spec error_response(module(), term(), opts()) :: map()
  def error_response(profile, reason, opts \\ []),
    do: Pipeline.error_response(Runtime.new(profile, opts), reason, nil)

  @doc """
  A failure response for error maps you built yourself, with atom keys
  (`:type`, `:message`, `:short_message`, `:vars`, `:fields`, `:path`).

  Only the keys are formatted for the client: no `AshRpc.Error` protocol, error
  handler or client naming of `fields` and `path` applies. Takes the
  `:manifest` option.

      AshRpc.failure_response(MyApp.RpcProfile, [
        %{
          type: "rate_limited",
          message: "Too many requests",
          short_message: "Rate limited",
          vars: %{},
          fields: [],
          path: []
        }
      ])
      #=> %{"success" => false, "errors" => [%{"type" => "rate_limited", "shortMessage" => "Rate limited", …}]}
  """
  @spec failure_response(module(), [map()], opts()) :: map()
  def failure_response(profile, errors, opts \\ []) when is_list(errors),
    do: Pipeline.format_response(Runtime.new(profile, opts), %{success: false, errors: errors})

  defp parse_error_response(runtime, reason, params, opts),
    do:
      Pipeline.error_response(runtime, reason, Pipeline.parse_error_scope(runtime, params, opts))

  # The runtime is built before this, so a broken manifest raises from the
  # caller unlogged, and the error response reuses it: `manifest/0` runs once
  # per request. Under `rescue_exceptions?/0` `false` nothing is rescued.
  defp rescuing(runtime, fun) do
    if rescue_exceptions?(runtime) do
      try do
        {:ok, fun.()}
      rescue
        e -> {:raised, Pipeline.error_response(runtime, e, nil), e, __STACKTRACE__}
      end
    else
      {:ok, fun.()}
    end
  end

  defp rescue_exceptions?(%Runtime{profile: nil}), do: true
  defp rescue_exceptions?(%Runtime{profile: profile}), do: profile.rescue_exceptions?()

  defp logged({:ok, response}), do: response

  defp logged({:raised, response, exception, stacktrace}) do
    Logger.error(Exception.format(:error, exception, stacktrace))
    response
  end
end
