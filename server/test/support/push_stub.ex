defmodule Narada.PushStub do
  @moduledoc """
  Test push adapter. Sends `{:push_deliver, notification}` to the calling process
  and returns `Process.get(:push_result, :ok)`.
  """
  @behaviour Narada.Push

  @impl true
  def deliver(%Narada.Push.Notification{} = notification) do
    send(self(), {:push_deliver, notification})
    Process.get(:push_result, :ok)
  end
end
