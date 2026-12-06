defmodule NaradaWeb.RateLimitClasses do
  @moduledoc """
  The rate limit class of every `/api/v1` route, as `%{{controller, action} => class}`, and of
  every client socket event (each channel's `event_classes/0`). `NaradaWeb.Plugs.RateLimit`
  looks a route up here. A route missing from the map is not limited, and the coverage test
  fails until it has a class. `/admin/v1` is exempt: the host backend holding the admin key is
  trusted.
  """
  alias NaradaWeb.{
    AttachmentController,
    DeviceController,
    MemberController,
    ReportController,
    RoomController,
    ServerController,
    SocketTicketController,
    SyncController,
    UserController
  }

  @classes %{
    {ServerController, :show} => :read,
    {RoomController, :show} => :read,
    {RoomController, :history} => :read,
    {RoomController, :replay} => :read,
    {RoomController, :search_v1} => :read,
    {UserController, :index} => :read,
    {DeviceController, :index} => :read,
    {AttachmentController, :download} => :read,
    {RoomController, :hide} => :write,
    {RoomController, :update_me} => :write,
    {MemberController, :delete} => :write,
    {RoomController, :edit_message} => :write,
    {RoomController, :delete_message} => :write,
    {RoomController, :hide_message} => :write,
    {ReportController, :create} => :write,
    {DeviceController, :register} => :write,
    {DeviceController, :revoke} => :write,
    {DeviceController, :checkpoint} => :write,
    {AttachmentController, :delete} => :write,
    {SyncController, :show} => :sync,
    {RoomController, :inbox} => :sync,
    {SocketTicketController, :create} => :socket_ticket,
    {RoomController, :read} => :receipt,
    {RoomController, :send_message} => :send,
    {RoomController, :set_reaction} => :reaction,
    {AttachmentController, :allocate} => :upload,
    {AttachmentController, :complete} => :upload,
    {AttachmentController, :attach} => :upload
  }

  @doc "Every `{controller, action}` with a class."
  @spec all() :: %{{module(), atom()} => atom()}
  def all, do: @classes

  @doc "The class of `controller`'s `action`, or `nil` when it has none."
  @spec for(module(), atom()) :: atom() | nil
  def for(controller, action), do: Map.get(@classes, {controller, action})

  @doc """
  Counts one socket event against its class in `event_classes` (a channel's `event_classes/0`)
  for `user_id`. An event without a class, such as an unknown one, is not counted.
  """
  @spec check_event(%{String.t() => atom()}, String.t(), String.t()) ::
          :ok | {:error, :rate_limited}
  def check_event(event_classes, event, user_id) do
    case Map.fetch(event_classes, event) do
      {:ok, class} -> Narada.RateLimit.check(user_id, class)
      :error -> :ok
    end
  end
end
