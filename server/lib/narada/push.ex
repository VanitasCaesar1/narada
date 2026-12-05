defmodule Narada.Push.Notification do
  @moduledoc "One push notification for one recipient."

  @enforce_keys [:recipient_id, :room_id, :message_id, :idempotency_key]
  defstruct [
    :recipient_id,
    :room_id,
    :message_id,
    :idempotency_key,
    :collapse_key,
    title: "New message",
    body: "",
    data: %{}
  ]

  @type t :: %__MODULE__{
          recipient_id: String.t(),
          room_id: String.t(),
          message_id: String.t(),
          title: String.t(),
          body: String.t(),
          data: map(),
          collapse_key: String.t() | nil,
          idempotency_key: String.t()
        }
end

defmodule Narada.Push do
  @moduledoc """
  Outbound push delivery. The adapter is `config :narada, :push_adapter`.

  The only adapter in this cut is `Narada.Push.Noop`, the default. The
  preview is always `none`: the notification carries the title "New message"
  and an empty body.
  """

  alias Narada.Push.Notification

  @callback deliver(Notification.t()) :: :ok | {:error, term()}

  @spec deliver(Notification.t()) :: :ok | {:error, term()}
  def deliver(%Notification{} = notification) do
    adapter().deliver(notification)
  rescue
    error -> {:error, error}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  def adapter, do: Application.get_env(:narada, :push_adapter, Narada.Push.Noop)
end

defmodule Narada.Push.Noop do
  @moduledoc "Discards every notification. The default adapter."
  @behaviour Narada.Push

  @impl true
  def deliver(%Narada.Push.Notification{}), do: :ok
end
