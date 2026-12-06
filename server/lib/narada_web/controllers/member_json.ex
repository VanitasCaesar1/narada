defmodule NaradaWeb.MemberJSON do
  @moduledoc """
  The `member` shape, for rooms and the admin API. Other members' read positions are not part
  of it: they come from `read_watermarks` in the room join reply and from `receipt.read`.
  """

  alias Narada.Chat.RoomMember

  @type t :: %{
          user_id: String.t(),
          role: String.t(),
          display_name: String.t() | nil,
          avatar_url: String.t() | nil,
          generation: integer(),
          joined_sequence: integer(),
          left_sequence: integer() | nil,
          history_start_sequence: integer()
        }

  @type admin :: %{
          user_id: String.t(),
          subject: String.t(),
          role: String.t(),
          display_name: String.t() | nil,
          avatar_url: String.t() | nil,
          generation: integer(),
          joined_sequence: integer(),
          left_sequence: integer() | nil,
          history_start_sequence: integer(),
          send_blocked: boolean()
        }

  @spec member(%RoomMember{}) :: t()
  def member(%RoomMember{} = member) do
    %{
      user_id: member.user_id,
      role: member.role,
      display_name: member.display_name,
      avatar_url: member.avatar_url,
      generation: member.generation,
      joined_sequence: member.joined_sequence,
      left_sequence: member.left_sequence,
      history_start_sequence: member.history_start_sequence
    }
  end

  @doc "The member with the host's `subject` and `send_blocked`, for `/admin/v1`."
  @spec admin_member(%RoomMember{}, String.t()) :: admin()
  def admin_member(%RoomMember{} = member, subject) when is_binary(subject) do
    member
    |> member()
    |> Map.merge(%{subject: subject, send_blocked: member.send_blocked})
  end

  # `render/3` entry point for the admin API.
  def admin(%{member: member, subject: subject}), do: %{data: admin_member(member, subject)}
end
