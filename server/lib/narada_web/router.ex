defmodule NaradaWeb.Router do
  use NaradaWeb, :router

  pipeline :api do
    plug :accepts, ["json"]
    plug NaradaWeb.AuthPlug
    plug NaradaWeb.Plugs.RateLimit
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

  scope "/api/v1", NaradaWeb do
    pipe_through :api

    get "/server", ServerController, :show
    post "/socket-ticket", SocketTicketController, :create
    get "/inbox", RoomController, :inbox
    get "/rooms/:room_id", RoomController, :show
    patch "/rooms/:room_id/me", RoomController, :update_me
    post "/rooms/:room_id/hide", RoomController, :hide
    post "/rooms/:room_id/read", RoomController, :read
    delete "/rooms/:room_id/members/:user_id", MemberController, :delete
    post "/rooms/:room_id/messages", RoomController, :send_message
    get "/rooms/:room_id/history", RoomController, :history
    get "/rooms/:room_id/events", RoomController, :replay
    get "/rooms/:room_id/search", RoomController, :search_v1
    patch "/rooms/:room_id/messages/:message_id", RoomController, :edit_message
    delete "/rooms/:room_id/messages/:message_id", RoomController, :delete_message
    post "/rooms/:room_id/messages/:message_id/hide", RoomController, :hide_message
    put "/rooms/:room_id/messages/:message_id/reaction", RoomController, :set_reaction
    post "/messages/:message_id/reports", ReportController, :create
    get "/users", UserController, :index
    get "/sync", SyncController, :show
    put "/devices/current", DeviceController, :register
    get "/devices", DeviceController, :index
    delete "/devices/current", DeviceController, :revoke
    patch "/devices/current/checkpoints", DeviceController, :checkpoint
    post "/rooms/:room_id/uploads", AttachmentController, :allocate
    post "/uploads/:upload_id/complete", AttachmentController, :complete
    post "/messages/:message_id/attachments", AttachmentController, :attach
    get "/attachments/:attachment_id/download", AttachmentController, :download
    delete "/attachments/:attachment_id", AttachmentController, :delete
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
