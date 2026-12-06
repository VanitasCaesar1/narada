defmodule NaradaWeb.Router do
  use NaradaWeb, :router

  pipeline :api do
    plug :accepts, ["json"]
    plug NaradaWeb.AuthPlug
  end

  pipeline :admin do
    plug :accepts, ["json"]
    plug NaradaWeb.Plugs.AdminAuth
  end

  # Only the /dev dashboard uses a cookie session; the API authenticates with bearer tokens.
  pipeline :dev_browser do
    plug :dev_session
    plug :fetch_session
    plug :protect_from_forgery
  end

  # The options are read per request. The endpoint plugs this router, so reading them from the
  # endpoint while the router compiles deadlocks a build with compile-time plug init (prod).
  @doc false
  def dev_session(conn, _opts) do
    Plug.Session.call(conn, Plug.Session.init(NaradaWeb.Endpoint.session_options()))
  end

  get "/health", NaradaWeb.HealthController, :show

  scope "/api", NaradaWeb do
    pipe_through :api

    get "/inbox", RoomController, :inbox
    get "/inbox/archived", RoomController, :archived
    get "/rooms/:id", RoomController, :show
    post "/rooms/:id/messages", RoomController, :send_message
    post "/rooms/:id/read", RoomController, :read
    patch "/rooms/:id/mute", RoomController, :mute
    patch "/rooms/:id/archive", RoomController, :archive
    delete "/rooms/:id", RoomController, :hide
    delete "/groups/:id/members/:user_id", GroupController, :remove_member
    post "/messages/:id/report", ReportController, :create
  end

  scope "/api/v1", NaradaWeb do
    pipe_through :api

    post "/socket-ticket", SocketTicketController, :create
    post "/rooms/:id/messages", RoomController, :send_message
    get "/rooms/:id/history", RoomController, :history
    get "/rooms/:id/events", RoomController, :replay
    patch "/rooms/:id/messages/:message_id", RoomController, :edit_message
    delete "/rooms/:id/messages/:message_id", RoomController, :delete_message
    put "/rooms/:id/messages/:message_id/reaction", RoomController, :set_reaction
    get "/sync", SyncController, :show
    put "/devices/current", DeviceController, :register
    get "/devices", DeviceController, :index
    delete "/devices/current", DeviceController, :revoke
    patch "/devices/current/checkpoints", DeviceController, :checkpoint
    post "/rooms/:id/uploads", AttachmentController, :allocate
    post "/uploads/:id/complete", AttachmentController, :complete
    post "/messages/:message_id/attachments", AttachmentController, :attach
    get "/attachments/:id/download", AttachmentController, :download
    delete "/attachments/:id", AttachmentController, :delete
    get "/rooms/:id/search", RoomController, :search_v1
  end

  scope "/admin/v1", NaradaWeb.Admin do
    pipe_through :admin

    put "/rooms/by-key/:external_key", RoomController, :upsert
    put "/rooms/:room_id/members/:subject", MemberController, :put
    delete "/rooms/:room_id/members/:subject", MemberController, :delete
    post "/users/:subject/suspend", UserController, :suspend
    post "/users/:subject/unsuspend", UserController, :unsuspend
    post "/tokens", TokenController, :create
    post "/rooms/:room_id/messages", MessageController, :create
  end

  if Application.compile_env(:narada, :dev_routes) do
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :dev_browser
      live_dashboard "/dashboard", metrics: NaradaWeb.Telemetry
    end
  end
end
