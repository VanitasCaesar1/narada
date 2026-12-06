defmodule NaradaWeb.MessageJSON do
  @moduledoc """
  The `message` shape, for HTTP bodies and channel replies. The message must have its
  `reactions`, `receipts` and `attachments` preloaded.
  """

  alias Narada.Chat.Message
  alias Narada.Timestamp
  alias NaradaWeb.ReceiptJSON

  @type t :: %{
          id: String.t(),
          room_id: String.t(),
          sender_id: String.t(),
          body: String.t() | nil,
          type: String.t(),
          custom: map(),
          silent: boolean(),
          client_message_id: String.t() | nil,
          reply_to_id: String.t() | nil,
          edited_at: String.t() | nil,
          deleted_at: String.t() | nil,
          sequence: integer(),
          revision: integer(),
          last_event_sequence: integer() | nil,
          created_at: String.t(),
          reactions: [%{user_id: String.t(), emoji: String.t()}],
          receipts: [ReceiptJSON.t()],
          attachments: [attachment()]
        }

  @type attachment :: %{
          id: String.t(),
          content_type: String.t(),
          size_bytes: integer(),
          filename: String.t(),
          metadata: map()
        }

  @spec message(%Message{}) :: t()
  def message(%Message{} = message) do
    %{
      id: message.id,
      room_id: message.room_id,
      sender_id: message.sender_id,
      body: message.body,
      type: message.type,
      custom: message.custom,
      silent: message.silent,
      client_message_id: message.client_message_id,
      reply_to_id: message.reply_to_id,
      edited_at: Timestamp.encode(message.edited_at),
      deleted_at: Timestamp.encode(message.deleted_at),
      sequence: message.sequence,
      revision: message.revision,
      last_event_sequence: message.last_event_sequence,
      created_at: Timestamp.encode(message.inserted_at),
      reactions: Enum.map(message.reactions, &%{user_id: &1.user_id, emoji: &1.emoji}),
      receipts: Enum.map(message.receipts, &ReceiptJSON.receipt(&1, message.room_id)),
      attachments: attachments(message)
    }
  end

  # A deleted message shows no files, whatever rows it still has.
  defp attachments(%Message{deleted_at: deleted_at}) when not is_nil(deleted_at), do: []

  defp attachments(%Message{attachments: attachments}) do
    Enum.map(attachments, fn attachment ->
      %{
        id: attachment.id,
        content_type: attachment.content_type,
        size_bytes: attachment.size_bytes,
        filename: attachment.filename,
        metadata: attachment.metadata
      }
    end)
  end

  @doc "The `{state, present}` result of `reaction:set`."
  @spec reaction_state(atom(), boolean()) :: %{state: atom(), present: boolean()}
  def reaction_state(state, present), do: %{state: state, present: present}

  # `render/3` entry points. A response body is `{"data": <shape>}`.

  def show(%{message: message}), do: %{data: message(message)}

  def reaction_set(%{state: state, present: present}),
    do: %{data: reaction_state(state, present)}

  def history(%{page: page}) do
    %{
      data: Enum.map(page.data, &message/1),
      has_more: page.has_more,
      next_before_sequence: page.next_before_sequence,
      next_after_sequence: page.next_after_sequence,
      history_start_sequence: page.history_start_sequence,
      history_end_sequence: page.history_end_sequence,
      membership_generation: page.membership_generation
    }
  end

  def search(%{page: page}) do
    %{
      data: Enum.map(page.data, &message/1),
      has_more: page.has_more,
      next_cursor: page.next_cursor,
      context: page.context && Enum.map(page.context, &message/1)
    }
  end
end
