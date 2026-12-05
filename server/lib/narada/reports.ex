defmodule Narada.Reports do
  @moduledoc "Persistent immutable moderation reports containing identifiers and audit metadata only."

  alias Narada.Chat
  alias Narada.Repo
  alias Narada.Reports.Report

  def report_message(message_id, reporter_id, reason) do
    with {:ok, message} <- Chat.get_reportable_message(message_id, reporter_id) do
      insert(%{
        room_id: message.room_id,
        reporter_id: reporter_id,
        reported_user_id: message.sender_id,
        source_type: "message",
        source_id: message.id,
        reason: normalize_reason(reason),
        audit_metadata: %{
          "message_type" => message.type,
          "message_sequence" => message.sequence,
          "message_inserted_at" => DateTime.to_iso8601(message.inserted_at)
        }
      })
    end
  end

  defp insert(attrs) do
    %Report{} |> Report.changeset(attrs) |> Repo.insert()
  end

  defp normalize_reason(reason) when is_binary(reason) and reason != "", do: reason
  defp normalize_reason(_reason), do: "unspecified"
end
