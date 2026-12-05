defmodule Narada.Chat.MessageNotificationWorker do
  use Oban.Worker,
    queue: :notifications,
    max_attempts: 5,
    unique: [period: 86_400, fields: [:args], keys: [:event_key]]

  alias Narada.Chat
  alias Narada.Push

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    case Chat.notification_payload(args) do
      {:ok, %{send_push: false}} -> {:ok, :skipped}
      {:ok, %{notification: notification}} -> deliver(notification)
      {:cancel, reason} -> {:cancel, to_string(reason)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp deliver(notification) do
    case Push.deliver(notification) do
      :ok -> {:ok, :delivered}
      {:error, reason} -> {:error, reason}
    end
  end
end
