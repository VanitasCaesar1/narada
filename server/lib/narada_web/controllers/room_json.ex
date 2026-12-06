defmodule NaradaWeb.RoomJSON do
  @moduledoc """
  The `room` shape and the room replies built from the same data.

  `room/1` is the one room object of `/inbox`, `/sync`, `GET /rooms/:room_id` and
  `inbox.updated`. It takes a row of `Narada.Chat.attach_visible_activity/1`:
  `%{room:, membership:, visible_last_message:, visible_unread_count:}`, with `room.members`
  preloaded.

  `version` is the user's sync high water, read before the room data. A client replaces its
  stored room only when `version` is at least the stored one.

  `high_water_sequence` is the ledger high water of the room (`left_sequence` for an ended
  epoch), the same meaning as in the join and read replies. `last_message_sequence` is the
  sequence of the last message the caller can see.
  """

  alias Narada.Chat
  alias Narada.Chat.{Message, Room, RoomMember}
  alias Narada.Policy
  alias Narada.Timestamp
  alias NaradaWeb.{MemberJSON, ReceiptJSON}

  @type t :: %{
          id: String.t(),
          kind: String.t(),
          external_key: String.t() | nil,
          name: String.t() | nil,
          last_message_at: String.t() | nil,
          last_message_preview: String.t() | nil,
          last_message_sender_id: String.t() | nil,
          last_message_sequence: integer(),
          unread_count: integer(),
          high_water_sequence: integer(),
          last_read_sequence: integer(),
          membership_generation: integer(),
          history_start_sequence: integer(),
          notifications_muted: boolean(),
          archived: boolean(),
          hidden: boolean(),
          version: non_neg_integer(),
          members: [MemberJSON.t()],
          policy: map()
        }

  @type row :: %{
          required(:room) => %Room{},
          required(:membership) => %RoomMember{},
          required(:visible_last_message) => %Message{} | nil,
          required(:visible_unread_count) => non_neg_integer(),
          required(:version) => non_neg_integer(),
          optional(atom()) => term()
        }

  @type join_reply :: %{
          protocol_version: 1,
          room_id: String.t(),
          kind: String.t(),
          policy: map(),
          high_water_sequence: integer(),
          event_floor_sequence: integer(),
          joined_sequence: integer(),
          membership_generation: integer(),
          history_start_sequence: integer(),
          last_read_sequence: integer(),
          read_watermarks: [ReceiptJSON.watermark()],
          unread_count: integer()
        }

  @type read_state :: %{
          room_id: String.t(),
          message_id: String.t(),
          read: boolean(),
          read_at: String.t() | nil,
          unread_count: integer(),
          last_read_sequence: integer(),
          high_water_sequence: integer()
        }

  @spec room(row()) :: t()
  def room(%{room: %Room{} = room, membership: %RoomMember{} = membership} = row) do
    latest = row.visible_last_message

    %{
      id: room.id,
      kind: room.kind,
      external_key: room.external_key,
      name: room.name,
      last_message_at: latest && Timestamp.encode(latest.inserted_at),
      last_message_preview: latest && Chat.message_preview(latest),
      last_message_sender_id: latest && Chat.preview_sender_id(latest),
      last_message_sequence: (latest && latest.sequence) || membership.history_start_sequence - 1,
      unread_count: row.visible_unread_count,
      high_water_sequence: membership.left_sequence || room.high_water_sequence,
      last_read_sequence: membership.last_read_sequence,
      membership_generation: membership.generation,
      history_start_sequence: membership.history_start_sequence,
      notifications_muted: membership.notifications_muted,
      archived: not is_nil(membership.archived_at),
      hidden: not is_nil(membership.hidden_at),
      version: row.version,
      members: Enum.map(room.members, &MemberJSON.member/1),
      policy: Policy.effective(room, membership)
    }
  end

  @doc """
  The reply to a `room:<room_id>` join, from `Narada.Ledger.join_metadata/2`'s
  `%{room:, member:, read_watermarks:}`, where `read_watermarks` are the active members.
  """
  @spec join_reply(%{room: %Room{}, member: %RoomMember{}, read_watermarks: [%RoomMember{}]}) ::
          join_reply()
  def join_reply(%{room: %Room{} = room, member: %RoomMember{} = member} = metadata) do
    %{
      protocol_version: 1,
      room_id: room.id,
      kind: room.kind,
      policy: Policy.effective(room, member),
      high_water_sequence: room.high_water_sequence,
      event_floor_sequence: room.event_floor_sequence,
      joined_sequence: member.joined_sequence,
      membership_generation: member.generation,
      history_start_sequence: member.history_start_sequence,
      last_read_sequence: member.last_read_sequence,
      read_watermarks: Enum.map(metadata.read_watermarks, &ReceiptJSON.watermark/1),
      unread_count: member.unread_count
    }
  end

  @doc "The result of marking a message read, from `Narada.Chat.read_state/3`."
  @spec read_state(%{room: %Room{}, member: %RoomMember{}, receipt: map()}) :: read_state()
  def read_state(%{room: %Room{} = room, member: %RoomMember{} = member, receipt: receipt}) do
    %{
      room_id: room.id,
      message_id: receipt.message_id,
      read: not is_nil(receipt.read_at),
      read_at: Timestamp.encode(receipt.read_at),
      unread_count: member.unread_count,
      last_read_sequence: member.last_read_sequence,
      high_water_sequence: room.high_water_sequence
    }
  end

  @doc "The caller's own inbox preferences, the `MemberPreferences` shape."
  @spec member_preferences(%RoomMember{}) :: %{
          notifications_muted: boolean(),
          archived: boolean()
        }
  def member_preferences(%RoomMember{} = member) do
    %{notifications_muted: member.notifications_muted, archived: not is_nil(member.archived_at)}
  end

  # `render/3` entry points. A response body is `{"data": <shape>}`.

  # The inbox is not paged yet; it carries the paging fields so it can be later without a
  # breaking change.
  def index(%{rooms: rows}),
    do: %{data: Enum.map(rows, &room/1), has_more: false, next_cursor: nil}

  def show(%{row: row}), do: %{data: room(row)}
  def read(%{state: state}), do: %{data: read_state(state)}
  def preferences(%{member: member}), do: %{data: member_preferences(member)}
end
