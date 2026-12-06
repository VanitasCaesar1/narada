defmodule Narada.Ledger.EventType do
  @moduledoc """
  The ledger event types and the one payload builder of each.

  Every `Narada.Ledger.insert_event/2` call takes its payload from here, so a stored payload
  has one shape per type: string keys, timestamps through `Narada.Timestamp`. Stored payloads
  change additively only, and a row is never rewritten except by redaction, which sets
  `body` to `nil`, `custom` to `%{}` and `redacted` to `true` on earlier `message.created`
  and `message.edited` rows.

  `render/2` turns a stored payload into the one a client receives: it fills the defaults of
  fields added after the row was written.
  """

  alias Narada.Attachments.Attachment
  alias Narada.Chat.{Message, Room, RoomMember}
  alias Narada.Timestamp
  alias NaradaWeb.MemberJSON

  @types ~w(
    message.created message.edited message.deleted
    reaction.added reaction.removed
    attachment.attached attachment.deleted
    membership.joined membership.updated membership.profile_updated membership.left
    room.updated
  )

  @type payload :: %{optional(String.t()) => term()}

  @doc "Every event type."
  @spec all() :: [String.t()]
  def all, do: @types

  @doc """
  The payload of `message.created` and `message.edited`: the message without `reactions` and
  `receipts`, which change only through `reaction.*` events.
  """
  @spec message(%Message{}) :: payload()
  def message(%Message{} = message) do
    %{
      "id" => message.id,
      "room_id" => message.room_id,
      "sender_id" => message.sender_id,
      "body" => message.body,
      "type" => message.type,
      "custom" => message.custom,
      "silent" => message.silent,
      "client_message_id" => message.client_message_id,
      "reply_to_id" => message.reply_to_id,
      "edited_at" => Timestamp.encode(message.edited_at),
      "deleted_at" => Timestamp.encode(message.deleted_at),
      "sequence" => message.sequence,
      "revision" => message.revision,
      "last_event_sequence" => message.last_event_sequence,
      "created_at" => Timestamp.encode(message.inserted_at),
      "redacted" => false
    }
  end

  @doc "The payload of `message.deleted`."
  @spec message_deleted(%Message{}) :: payload()
  def message_deleted(%Message{} = message) do
    %{
      "id" => message.id,
      "room_id" => message.room_id,
      "sequence" => message.sequence,
      "revision" => message.revision,
      "last_event_sequence" => message.last_event_sequence,
      "deleted_at" => Timestamp.encode(message.deleted_at)
    }
  end

  @doc "The payload of `reaction.added` and `reaction.removed`."
  @spec reaction(String.t(), String.t(), String.t()) :: payload()
  def reaction(message_id, user_id, emoji),
    do: %{"message_id" => message_id, "user_id" => user_id, "emoji" => emoji}

  @doc "The payload of `attachment.attached`."
  @spec attachment_attached(String.t(), [String.t()]) :: payload()
  def attachment_attached(message_id, attachment_ids),
    do: %{"message_id" => message_id, "attachment_ids" => attachment_ids}

  @doc "The payload of `attachment.deleted`."
  @spec attachment_deleted(String.t(), String.t() | nil) :: payload()
  def attachment_deleted(attachment_id, message_id),
    do: %{"attachment_id" => attachment_id, "message_id" => message_id}

  @doc """
  The payload of `membership.joined` and `membership.profile_updated`: the member object plus
  `room_id`.
  """
  @spec membership(%RoomMember{}) :: payload()
  def membership(%RoomMember{} = member) do
    member |> MemberJSON.member() |> stringify() |> Map.put("room_id", member.room_id)
  end

  @doc "The payload of `membership.updated`: the member and the names of the fields that changed."
  @spec membership_updated(%RoomMember{}, [String.t()]) :: payload()
  def membership_updated(%RoomMember{} = member, changed),
    do: member |> membership() |> Map.put("changed", changed)

  @doc """
  The payload of `membership.left`. `cause` is `"left"`, `"removed"` or `"removed_by_host"`;
  `reason` is the host's optional free text for `"removed_by_host"`, else `nil`.
  """
  @spec membership_left(%RoomMember{}, String.t(), String.t() | nil) :: payload()
  def membership_left(%RoomMember{} = member, cause, reason) do
    member |> membership() |> Map.merge(%{"cause" => cause, "reason" => reason})
  end

  @doc "The payload of `room.updated`."
  @spec room_updated(%Room{}, [String.t()]) :: payload()
  def room_updated(%Room{} = room, changed) do
    %{
      "room_id" => room.id,
      "name" => room.name,
      "frozen" => room.frozen,
      "send_until" => Timestamp.encode(room.send_until),
      "changed" => changed
    }
  end

  @doc """
  The payload a client receives for a stored `payload` of `type`: defaults for fields added
  after the row was written (`redacted` is `false` unless redaction set it).

  `attachments_by_message_id` maps a message id to its active attachment rows in client order
  (`Narada.Attachments.active_by_message_ids/2`). `message.created` and `message.edited` take their
  `attachments` from it: `[]` for a message with none and for a redacted payload. Attachments
  are read when the event is rendered, never stored in the payload.
  """
  @spec render(String.t(), map(), %{String.t() => [%Attachment{}]}) :: map()
  def render(type, payload, attachments_by_message_id)
      when type in ["message.created", "message.edited"] do
    payload = Map.put_new(payload, "redacted", false)

    attachments =
      if payload["redacted"], do: [], else: Map.get(attachments_by_message_id, payload["id"], [])

    Map.put(payload, "attachments", Enum.map(attachments, &attachment/1))
  end

  def render(_type, payload, _attachments_by_message_id), do: payload

  @doc "The `attachments` entry of a message: the file's public fields."
  @spec attachment(%Attachment{}) :: payload()
  def attachment(%Attachment{} = attachment) do
    %{
      "id" => attachment.id,
      "content_type" => attachment.content_type,
      "size_bytes" => attachment.size_bytes,
      "filename" => attachment.filename,
      "metadata" => attachment.metadata
    }
  end

  @doc "`render/3` with no attachments loaded."
  @spec render(String.t(), map()) :: map()
  def render(type, payload), do: render(type, payload, %{})

  defp stringify(map), do: Map.new(map, fn {key, value} -> {Atom.to_string(key), value} end)
end
