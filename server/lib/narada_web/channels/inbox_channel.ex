defmodule NaradaWeb.InboxChannel do
  use NaradaWeb, :channel

  alias Narada.Chat

  @impl true
  def join("inbox:" <> user_id, _payload, socket) do
    if user_id == socket.assigns.user_id do
      :ok = Phoenix.PubSub.subscribe(Narada.PubSub, Chat.inbox_topic(user_id))
      {:ok, socket}
    else
      {:error, NaradaWeb.ErrorJSON.from_reason(:forbidden)}
    end
  end

  @impl true
  def handle_info({event, payload}, socket) when is_binary(event) do
    push(socket, event, payload)
    {:noreply, socket}
  end

  # The inbox topic takes no client events.
  @impl true
  def handle_in(_event, _payload, socket),
    do: {:reply, {:error, NaradaWeb.ErrorJSON.from_reason(:unknown_event)}, socket}
end
