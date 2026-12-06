defmodule NaradaWeb.MessageParams do
  @moduledoc """
  Builds the `Narada.Chat.MessageParams` structs from a request map, for HTTP and the socket
  alike, so one malformed request gets the same reason on both transports.

  Only JSON types are checked here (see `NaradaWeb.Params`). The database checks stay in
  `Narada.Chat`: `reserved_type` for `type: "system"` and `:invalid_reply` for a missing or
  deleted reply target. Unknown keys are ignored. A controller passes
  `Map.merge(conn.body_params, conn.path_params)`; `message_id` is passed separately because it
  comes from the path or the channel payload and follows the path-id rule.

  Reasons: `:invalid_payload` (not an object, or a wrong type with no reason of its own),
  `:invalid_silent`, `:invalid_reply`, `:too_many_attachments` (more than 10 `attachments`),
  `:invalid_upload_ids` (`attachments` is not a list of distinct UUIDs), `:invalid_operation_id`
  (a missing or malformed `client_message_id` or `operation_id`), `:invalid_expected_revision`
  and `:invalid_reaction`.
  """

  alias Narada.Chat.MessageParams.{Delete, Edit, Reaction, Send}
  alias NaradaWeb.Params

  @max_attachments 10

  @spec send(term()) :: {:ok, Send.t()} | {:error, atom()}
  def send(params) when is_map(params) do
    with {:ok, client_message_id} <- operation_id(params, "client_message_id"),
         {:ok, body} <- Params.fetch(params, "body", :string, reason: :invalid_payload),
         {:ok, type} <-
           Params.fetch(params, "type", :string, default: "text", reason: :invalid_payload),
         {:ok, custom} <-
           Params.fetch(params, "custom", :map, default: %{}, reason: :invalid_payload),
         {:ok, silent} <-
           Params.fetch(params, "silent", :boolean, default: false, reason: :invalid_silent),
         {:ok, reply_to_id} <- Params.fetch(params, "reply_to_id", :uuid, reason: :invalid_reply),
         {:ok, attachments} <-
           Params.fetch(params, "attachments", {:distinct_uuids, @max_attachments},
             default: [],
             reason: :invalid_upload_ids,
             too_many_reason: :too_many_attachments
           ) do
      {:ok,
       %Send{
         client_message_id: client_message_id,
         body: body,
         type: type,
         custom: custom,
         silent: silent,
         reply_to_id: reply_to_id,
         attachments: attachments
       }}
    end
  end

  def send(_params), do: {:error, :invalid_payload}

  @spec edit(term(), term()) :: {:ok, Edit.t()} | {:error, atom()}
  def edit(params, message_id) when is_map(params) do
    with {:ok, operation_id} <- operation_id(params, "operation_id"),
         {:ok, expected_revision} <- expected_revision(params),
         {:ok, body} <-
           Params.fetch(params, "body", :string, required: true, reason: :invalid_payload) do
      {:ok,
       %Edit{
         operation_id: operation_id,
         message_id: message_id,
         expected_revision: expected_revision,
         body: body
       }}
    end
  end

  def edit(_params, _message_id), do: {:error, :invalid_payload}

  @spec delete(term(), term()) :: {:ok, Delete.t()} | {:error, atom()}
  def delete(params, message_id) when is_map(params) do
    with {:ok, operation_id} <- operation_id(params, "operation_id"),
         {:ok, expected_revision} <- expected_revision(params) do
      {:ok,
       %Delete{
         operation_id: operation_id,
         message_id: message_id,
         expected_revision: expected_revision
       }}
    end
  end

  def delete(_params, _message_id), do: {:error, :invalid_payload}

  @spec reaction(term(), term()) :: {:ok, Reaction.t()} | {:error, atom()}
  def reaction(params, message_id) when is_map(params) do
    with {:ok, operation_id} <- operation_id(params, "operation_id"),
         {:ok, emoji} <-
           Params.fetch(params, "emoji", :string,
             required: true,
             min: 1,
             reason: :invalid_reaction
           ),
         {:ok, present} <-
           Params.fetch(params, "present", :boolean, required: true, reason: :invalid_payload) do
      {:ok,
       %Reaction{
         operation_id: operation_id,
         message_id: message_id,
         emoji: emoji,
         present: present
       }}
    end
  end

  def reaction(_params, _message_id), do: {:error, :invalid_payload}

  defp operation_id(params, key),
    do: Params.fetch(params, key, :uuid, required: true, reason: :invalid_operation_id)

  defp expected_revision(params) do
    Params.fetch(params, "expected_revision", :pos_integer,
      required: true,
      reason: :invalid_expected_revision
    )
  end
end
