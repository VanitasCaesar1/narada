defmodule NaradaWeb.ErrorCodes do
  @moduledoc """
  The error catalog of the client API (`/api/v1`, the socket) and the admin API (`/admin/v1`):
  each code with its HTTP status, fixed English message, client action and meaning.

  `mix narada.gen.errors` writes the catalog to `docs/protocol/errors.md` and
  `docs/protocol/errors.json`.

  Domain code returns named reasons. `from_reason/1` maps one to `{code, details}` through the
  `@reasons` table, and `NaradaWeb.ErrorJSON.error/2` renders the pair as the error object.
  """

  require Logger

  # {code, status, client action, message, meaning}. The order is the order of the docs.
  @catalog [
    {:invalid_request, 400, :fix_request, "The request is malformed.",
     "A parameter or body field is missing, has the wrong type or format, or the channel event is unknown. `details.reason` names the check that failed."},
    {:unauthorized, 401, :reauthenticate, "Missing, invalid or expired credentials.",
     "The bearer token or admin key is absent, malformed, expired or not accepted."},
    {:forbidden, 403, :give_up, "You are not allowed to do this.",
     "The caller may not act on this object, for example editing another member's message or joining another user's `inbox:` or `presence:` topic."},
    {:not_permitted, 403, :give_up, "Your role does not allow this action in this room.",
     "The room policy does not grant the action to the member's role in this kind of room."},
    {:room_frozen, 403, :give_up, "The room is read-only.",
     "The room is frozen, so writes are refused."},
    {:send_window_closed, 403, :give_up, "The sending window of this room has closed.",
     "The room's `send_until` time has passed."},
    {:send_blocked, 403, :give_up, "Sending is blocked for your membership.",
     "The host set `send_blocked` on the membership."},
    {:edit_window_closed, 403, :give_up, "The time allowed for editing this message has passed.",
     "The edit window of the room policy has elapsed."},
    {:delete_window_closed, 403, :give_up,
     "The time allowed for deleting this message has passed.",
     "The delete window of the room policy has elapsed."},
    {:account_suspended, 403, :give_up, "The account is suspended.",
     "The host suspended the user."},
    {:device_revoked, 403, :reauthenticate, "The device has been revoked.",
     "The device is revoked or unknown. Register the device again with a fresh installation."},
    {:token_mint_disabled, 403, :give_up, "Token minting is disabled.",
     "Admin only. The deployment does not allow `POST /admin/v1/tokens`."},
    {:not_found, 404, :give_up, "Not found.", "No route or resource matches the request."},
    {:room_not_found, 404, :give_up, "Room not found.",
     "The room does not exist, or the caller is not an active member of it."},
    {:user_not_found, 404, :give_up, "User not found.", "No such user."},
    {:message_not_found, 404, :give_up, "Message not found.",
     "The message does not exist, is not in this room or is not visible to the caller."},
    {:upload_not_found, 404, :give_up, "Upload not found.",
     "The upload session does not exist or belongs to another user."},
    {:attachment_not_found, 404, :give_up, "Attachment not found.",
     "The attachment does not exist or the caller may not use it."},
    {:device_not_found, 404, :give_up, "Device not found.",
     "No device of the caller has this installation id."},
    {:not_acceptable, 406, :fix_request, "The server cannot answer in an accepted format.",
     "The `Accept` header excludes JSON."},
    {:stale_revision, 409, :refetch, "The message was changed; fetch its current revision.",
     "`expected_revision` is not the message's current revision. `details.current_revision` holds it."},
    {:cursor_below_floor, 409, :resync, "The cursor is older than the retained history.",
     "The requested sequence is below the floor. `details.floor_sequence` holds the lowest usable value."},
    {:cursor_after_high_water, 409, :resync, "The cursor is beyond the latest sequence.",
     "The requested sequence is above the room's high water. `details.high_water_sequence` holds it."},
    {:sync_cursor_expired, 409, :resync, "The sync cursor can no longer be used.",
     "The sync cursor expired, is below the floor, is above the high water, or was not issued to this user. Start again without a cursor."},
    {:upload_incomplete, 409, :fix_request, "The object has not been uploaded yet.",
     "The storage service does not have the object. Upload it, then complete the session again."},
    {:upload_invalid_state, 409, :refetch,
     "The upload session cannot be used in its current state.",
     "The session expired, was abandoned, is not completed or is already attached."},
    {:version_conflict, 409, :refetch, "The presence intent was changed elsewhere.",
     "The intent version is not the current one. `details.intent` and `details.intent_version` hold the current values."},
    {:member_limit, 409, :give_up, "The room has reached its member limit.",
     "The room already holds the most members it may have. `details.max_members` holds the limit."},
    {:last_admin, 409, :give_up, "A room needs at least one admin.",
     "The change would leave the group without an admin."},
    {:direct_members_fixed, 409, :give_up, "The members of a direct room cannot be changed.",
     "Direct rooms keep their two members."},
    {:kind_mismatch, 409, :give_up, "The room exists with another kind.",
     "Admin only. The room key is already used by a room of the other kind."},
    {:user_suspended, 409, :give_up, "The user is suspended.",
     "Admin only. The operation needs an active user."},
    {:payload_too_large, 413, :fix_request, "The request body is too large.",
     "The body exceeds the size the server accepts."},
    {:unsupported_media_type, 415, :fix_request, "The request body must be JSON.",
     "A request with a body must send `Content-Type: application/json`."},
    {:validation_failed, 422, :fix_request, "The request is invalid.",
     "One or more fields failed validation. `details.fields` lists them."},
    {:operation_conflict, 422, :fix_request,
     "The same operation id was used for a different request.",
     "An operation id is bound to the request that first used it."},
    {:message_deleted, 422, :refetch, "The message was deleted.",
     "The message is deleted and can no longer change."},
    {:system_message, 422, :give_up, "System messages cannot be changed.",
     "Only messages of type `system`, which the server writes, cannot be edited or deleted."},
    {:reserved_type, 422, :fix_request, "This message type is reserved for the server.",
     "Clients may not send messages of type `system`."},
    {:file_too_large, 422, :fix_request, "The file is larger than the upload limit.",
     "The declared size exceeds the limit. `details.max_bytes` holds it."},
    {:file_type_not_allowed, 422, :fix_request, "This file type is not allowed.",
     "The declared content type is not accepted for uploads."},
    {:invalid_size, 422, :fix_request, "The declared file size is invalid.",
     "The size is missing, not an integer or not positive."},
    {:invalid_checksum, 422, :fix_request, "The file checksum is invalid.",
     "A checksum is missing or is not a hex digest of the right length."},
    {:verification_mismatch, 422, :fix_request,
     "The uploaded file does not match its declaration.",
     "The stored object differs in size or content type from the declaration. The session was abandoned."},
    {:sender_required, 422, :give_up, "A sender_subject is required for this message type.",
     "Admin only. Text and custom messages need a sender."},
    {:sender_not_member, 422, :give_up, "The sender is not an active member of the room.",
     "Admin only. The sender must be an active member."},
    {:rate_limited, 429, :retry_after, "Too many requests.",
     "The per-user limit for this action is used up. Wait `details.retry_after` seconds."},
    {:internal, 500, :retry_backoff, "Internal error.",
     "The server failed. Retry with backoff, and report it if it persists."},
    {:auth_unavailable, 503, :retry_backoff, "Authentication is temporarily unavailable.",
     "The server cannot verify tokens right now, or authentication is not configured."},
    {:storage_unavailable, 503, :retry_backoff, "File storage is temporarily unavailable.",
     "The storage service did not answer."},
    {:storage_not_configured, 503, :give_up, "File storage is not configured.",
     "This deployment has no storage service, so uploads and downloads are off."}
  ]

  @actions [
    :fix_request,
    :retry_after,
    :retry_backoff,
    :reauthenticate,
    :resync,
    :refetch,
    :give_up
  ]

  @invalid_request_reasons ~w(
    invalid_cursor invalid_limit invalid_payload invalid_reaction invalid_filter
    invalid_checkpoint invalid_operation_id invalid_expected_revision invalid_reply
    invalid_silent invalid_file_count too_many_attachments invalid_upload_ids
    invalid_user_ids invalid_user_id invalid_intent invalid_version invalid_activity
    invalid_dm_members invalid_preferences invalid_generation invalid_installation_id
    too_many_user_ids invalid_device_id unknown_event
  )a

  @token_reasons ~w(
    missing_token invalid_token invalid_issuer invalid_audience invalid_algorithm
    invalid_expiration not_yet_valid invalid_subject invalid_issued_at
  )a

  # {reason key, code, details kind}. The key is an atom, `{tag, size}` for a tuple of that size
  # whose first element is `tag`, or `{:struct, module}`. A same-name row is only for codes that
  # clients can reach. `from_reason/1` is generated from this table.
  @reasons [
             {:not_member, :room_not_found, :none},
             {:target_not_member, :user_not_found, :none},
             {:invalid_around_message, :message_not_found, :none},
             {:room_not_found, :room_not_found, :none},
             {:message_not_found, :message_not_found, :none},
             {:user_not_found, :user_not_found, :none},
             {:upload_not_found, :upload_not_found, :none},
             {:attachment_not_found, :attachment_not_found, :none},
             {:device_not_found, :device_not_found, :none},
             {:forbidden, :forbidden, :none},
             {:not_permitted, :not_permitted, :none},
             {:send_blocked, :send_blocked, :none},
             {:account_suspended, :account_suspended, :none},
             {:room_frozen, :room_frozen, :none},
             {:send_window_closed, :send_window_closed, :none},
             {:edit_window_closed, :edit_window_closed, :none},
             {:delete_window_closed, :delete_window_closed, :none},
             {:device_revoked, :device_revoked, :none},
             {:auth_unavailable, :auth_unavailable, :none},
             {:auth_not_configured, :auth_unavailable, :none},
             {{:struct, Ecto.Changeset}, :validation_failed, :fields},
             {{:stale_revision, 2}, :stale_revision, :current_revision},
             {:operation_conflict, :operation_conflict, :none},
             {{:history_floor, 2}, :cursor_below_floor, :floor_sequence},
             {{:event_floor, 2}, :cursor_below_floor, :floor_sequence},
             {{:after_high_water, 2}, :cursor_after_high_water, :high_water_sequence},
             {:sync_cursor_expired, :sync_cursor_expired, :none},
             {:message_deleted, :message_deleted, :none},
             {:system_message, :system_message, :none},
             {:reserved_type, :reserved_type, :none},
             {{:member_limit, 2}, :member_limit, :max_members},
             {:last_admin, :last_admin, :none},
             {:direct_members_fixed, :direct_members_fixed, :none},
             {:not_group, :direct_members_fixed, :none},
             {{:file_too_large, 2}, :file_too_large, :max_bytes},
             {:file_type_not_allowed, :file_type_not_allowed, :none},
             {:invalid_size, :invalid_size, :none},
             {:invalid_checksum, :invalid_checksum, :none},
             {:verification_mismatch, :verification_mismatch, :none},
             {:upload_incomplete, :upload_incomplete, :none},
             {:upload_invalid_state, :upload_invalid_state, :none},
             {{:version_conflict, 3}, :version_conflict, :version_conflict},
             {:rate_limited, :rate_limited, :retry_after},
             {:storage_unavailable, :storage_unavailable, :none},
             {:storage_not_configured, :storage_not_configured, :none}
           ] ++
             Enum.map(@token_reasons, &{&1, :unauthorized, :none}) ++
             Enum.map(@invalid_request_reasons, &{&1, :invalid_request, :reason})

  # Reasons only the admin API returns. `from_reason(reason, :admin)` maps them to themselves.
  @admin_reasons [
    :token_mint_disabled,
    :kind_mismatch,
    :user_suspended,
    :sender_required,
    :sender_not_member
  ]

  @codes Enum.map(@catalog, &elem(&1, 0))
  @by_code Map.new(@catalog, fn {code, status, action, message, meaning} ->
             {code, {status, action, message, meaning}}
           end)

  for {code, _status, _action, _message, _meaning} <- @catalog,
      Enum.count(@catalog, &(elem(&1, 0) == code)) > 1 do
    raise "duplicate error code #{code}"
  end

  for {_key, code, _kind} <- @reasons, code not in @codes do
    raise "the reason table names #{inspect(code)}, which is not in the catalog"
  end

  @doc "Every code in the catalog, in catalog order."
  @spec codes() :: [atom()]
  def codes, do: @codes

  @doc "The client actions."
  @spec actions() :: [atom()]
  def actions, do: @actions

  @doc "`true` when `code` is in the catalog."
  @spec known?(term()) :: boolean()
  def known?(code), do: is_atom(code) and is_map_key(@by_code, code)

  @doc "The HTTP status of a catalog code."
  @spec status(atom()) :: pos_integer()
  def status(code), do: @by_code |> Map.fetch!(code) |> elem(0)

  @doc "The client action of a catalog code."
  @spec action(atom()) :: atom()
  def action(code), do: @by_code |> Map.fetch!(code) |> elem(1)

  @doc "The fixed English message of a catalog code."
  @spec message(atom()) :: String.t()
  def message(code), do: @by_code |> Map.fetch!(code) |> elem(2)

  @doc "What a catalog code means."
  @spec meaning(atom()) :: String.t()
  def meaning(code), do: @by_code |> Map.fetch!(code) |> elem(3)

  @doc "The reason table: `[{reason_key, code, details_kind}]`."
  @spec reasons() :: [{term(), atom(), atom()}]
  def reasons, do: @reasons

  @doc "Reasons that only the admin API returns."
  @spec admin_reasons() :: [atom()]
  def admin_reasons, do: @admin_reasons

  @doc "The catalog as the records of `docs/protocol/errors.json`."
  @spec records() :: [map()]
  def records do
    Enum.map(@catalog, fn {code, status, action, message, meaning} ->
      %{
        code: Atom.to_string(code),
        status: status,
        client_action: Atom.to_string(action),
        message: message,
        meaning: meaning
      }
    end)
  end

  @doc "The catalog as pretty JSON (an array of `records/0`), with a trailing newline."
  @spec to_json() :: String.t()
  def to_json do
    records()
    |> Enum.map(fn record ->
      Jason.OrderedObject.new([
        {"code", record.code},
        {"status", record.status},
        {"client_action", record.client_action},
        {"message", record.message},
        {"meaning", record.meaning}
      ])
    end)
    |> Jason.encode!(pretty: true)
    |> Kernel.<>("\n")
  end

  @doc "The `Code | Status | Client action | Message | Meaning` markdown table."
  @spec to_markdown_table() :: String.t()
  def to_markdown_table do
    rows =
      Enum.map(records(), fn r ->
        cells = [
          "`#{r.code}`",
          Integer.to_string(r.status),
          "`#{r.client_action}`",
          escape_cell(r.message),
          escape_cell(r.meaning)
        ]

        "| " <> Enum.join(cells, " | ") <> " |"
      end)

    Enum.join(
      ["| Code | Status | Client action | Message | Meaning |", "|---|---|---|---|---|" | rows],
      "\n"
    )
  end

  defp escape_cell(text), do: String.replace(text, "|", "\\|")

  @doc """
  Maps a domain reason to `{code, details}`. A reason in the `@reasons` table takes its code and
  details from it. Anything else is `internal` and is logged.
  """
  @spec from_reason(term()) :: {atom(), map()}
  for {key, code, kind} <- @reasons do
    case key do
      {:struct, module} ->
        def from_reason(%unquote(module){} = reason),
          do: {unquote(code), details(unquote(kind), reason)}

      {tag, size} when is_integer(size) ->
        def from_reason(reason)
            when is_tuple(reason) and tuple_size(reason) == unquote(size) and
                   elem(reason, 0) == unquote(tag),
            do: {unquote(code), details(unquote(kind), reason)}

      atom when is_atom(atom) ->
        def from_reason(unquote(atom) = reason),
          do: {unquote(code), details(unquote(kind), reason)}
    end
  end

  def from_reason(reason) do
    Logger.error("unmapped error reason: " <> inspect(reason, limit: 20, printable_limit: 200))
    {:internal, %{}}
  end

  @doc """
  Like `from_reason/1`, and the admin-only reasons map to themselves. Admin controllers use it.
  """
  @spec from_reason(term(), :admin) :: {atom(), map()}
  def from_reason(reason, :admin) when reason in @admin_reasons, do: {reason, %{}}
  def from_reason(reason, :admin), do: from_reason(reason)

  defp details(:none, _reason), do: %{}
  defp details(:reason, reason), do: %{reason: Atom.to_string(reason)}
  defp details(:fields, changeset), do: %{fields: changeset_fields(changeset)}
  defp details(:current_revision, {_, revision}), do: %{current_revision: revision}
  defp details(:floor_sequence, {_, floor}), do: %{floor_sequence: floor}
  defp details(:high_water_sequence, {_, high_water}), do: %{high_water_sequence: high_water}
  defp details(:max_members, {_, max}), do: %{max_members: max}
  defp details(:max_bytes, {_, max}), do: %{max_bytes: max}
  defp details(:retry_after, _reason), do: %{retry_after: Narada.RateLimit.retry_after()}

  defp details(:version_conflict, {_, intent, version}),
    do: %{intent: intent, intent_version: version}

  @doc """
  The `details.fields` list of a changeset: `[%{field, code, message, limit}]`, sorted by field.
  `code` comes from the validation metadata: `required`, `too_long`, `too_short`,
  `invalid_format`, `not_allowed`, else `invalid`. `limit` is the bound of a length error, else
  `nil`. A nested changeset's field is `parent.child`.
  """
  @spec changeset_fields(Ecto.Changeset.t()) :: [map()]
  def changeset_fields(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {message, opts} -> field_error(message, opts) end)
    |> flatten_fields(nil)
    |> Enum.sort_by(& &1.field)
  end

  defp field_error(message, opts) do
    %{
      code: field_code(Keyword.get(opts, :validation), Keyword.get(opts, :kind)),
      message: interpolate_message(message, opts),
      limit: field_limit(Keyword.get(opts, :validation), Keyword.get(opts, :count))
    }
  end

  defp field_code(:required, _kind), do: "required"
  defp field_code(:length, :max), do: "too_long"
  defp field_code(:length, :min), do: "too_short"
  defp field_code(:format, _kind), do: "invalid_format"

  defp field_code(validation, _kind) when validation in [:inclusion, :exclusion],
    do: "not_allowed"

  defp field_code(_validation, _kind), do: "invalid"

  defp field_limit(:length, count) when is_integer(count), do: count
  defp field_limit(_validation, _count), do: nil

  defp interpolate_message(message, opts) do
    Regex.replace(~r"%{(\w+)}", message, fn _, key ->
      Enum.find_value(opts, key, fn {k, v} -> if to_string(k) == key, do: interpolate(v) end)
    end)
  end

  defp interpolate(value) when is_binary(value), do: value
  defp interpolate(value) when is_atom(value) or is_number(value), do: to_string(value)
  defp interpolate(value), do: inspect(value)

  # Nested changesets give nested maps and lists; the fields list wants flat dotted names.
  defp flatten_fields(errors, prefix) do
    Enum.flat_map(errors, fn {field, value} ->
      name = if prefix, do: "#{prefix}.#{field}", else: to_string(field)
      flatten_value(name, value)
    end)
  end

  defp flatten_value(name, [%{code: _} | _] = items),
    do: Enum.map(items, &Map.put(&1, :field, name))

  defp flatten_value(name, nested) when is_map(nested), do: flatten_fields(nested, name)

  defp flatten_value(name, nested) when is_list(nested) do
    nested
    |> Enum.with_index()
    |> Enum.flat_map(fn {item, index} -> flatten_value("#{name}.#{index}", item) end)
  end
end
