defmodule Bench.Client do
  @moduledoc """
  One simulated user: one process holding one WebSocket.

  It registers a device, fetches a socket ticket, opens the socket with the ticket subprotocol
  and joins `inbox:<user_id>`, `presence:<user_id>` (with an `activity`) and its one
  `room:<room_id>`, all with Phoenix V2 frames. Once the three joins are answered the client
  counts as connected. From then on it:

    * sends a heartbeat every 30 seconds;
    * sends `receipt:delivered` for every `message.created` another member sent;
    * sends `receipt:read` for the latest such message every 10 seconds, when there is a new
      one (the read receipt of an active room);
    * sends one `typing` event every 10 seconds while it is an active sender, that is, while it
      has sent a message in the last 30 seconds (`note_sent/1`);
    * records the arrival time of every `message.created` `room.event` by `client_message_id`.

  A client never reconnects: a failure is counted by code in `Bench.Metrics` and the process
  stops, so a flaky server shows up in the report instead of being healed by the harness.
  """

  use GenServer, restart: :temporary

  alias Bench.{Api, Frame, Metrics}

  @heartbeat_ms 30_000
  @read_ms 10_000
  @typing_ms 10_000
  @active_sender_us 30_000_000
  @connect_timeout_ms 30_000

  @type args :: %{
          user: Bench.Setup.user(),
          url: String.t(),
          activity: String.t()
        }

  @doc "Starts a client under `Bench.ClientSupervisor`."
  @spec start(Bench.Setup.user(), String.t()) :: DynamicSupervisor.on_start_child()
  def start(user, url) do
    DynamicSupervisor.start_child(
      Bench.ClientSupervisor,
      {__MODULE__, %{user: user, url: url, activity: "active"}}
    )
  end

  def start_link(args),
    do: GenServer.start_link(__MODULE__, args, name: via(args.user.user_id))

  @doc "Tells the client its user just sent a message, which makes it an active sender."
  @spec note_sent(String.t()) :: :ok
  def note_sent(user_id), do: GenServer.cast(via(user_id), :sent)

  defp via(user_id), do: {:via, Registry, {Bench.Registry, user_id}}

  @impl true
  def init(args) do
    Metrics.incr(:started)
    {:ok, %{args: args, stage: :connecting}, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, %{args: %{user: user, url: url}} = state) do
    api = Api.new(url, user.token)

    with {:ok, device_id} <- register_device(api, user),
         {:ok, ticket} <- socket_ticket(api, device_id),
         {:ok, state} <- open_socket(state, url, ticket) do
      Process.send_after(self(), :connect_timeout, @connect_timeout_ms)
      {:noreply, state}
    else
      {:error, code} -> fail(state, code)
    end
  end

  defp register_device(api, user) do
    body = %{installation_id: "bench-" <> user.user_id, platform: "bench"}

    case Api.request(api, :put, "/api/v1/devices/current", body) do
      {:ok, _status, %{"data" => %{"id" => id}}} -> {:ok, id}
      {:error, code} -> {:error, code}
    end
  end

  defp socket_ticket(api, device_id) do
    case Api.request(api, :post, "/api/v1/socket-ticket", %{device_id: device_id}) do
      {:ok, _status, %{"data" => %{"ticket" => ticket}}} -> {:ok, ticket}
      {:error, code} -> {:error, code}
    end
  end

  # The socket address comes from `--url`, not from the ticket's `socket_url`: the server may be
  # reached through another name than its public one.
  defp open_socket(state, url, ticket) do
    uri = URI.parse(url)
    {http, ws} = if uri.scheme == "https", do: {:https, :wss}, else: {:http, :ws}
    headers = [{"sec-websocket-protocol", Frame.subprotocols(ticket)}]

    with {:ok, conn} <- Mint.HTTP.connect(http, uri.host, uri.port, protocols: [:http1]),
         {:ok, conn, ref} <-
           Mint.WebSocket.upgrade(ws, conn, "/socket/websocket?vsn=2.0.0", headers) do
      {:ok,
       Map.merge(state, %{
         conn: conn,
         ref: ref,
         websocket: nil,
         stage: :upgrading,
         status: nil,
         resp_headers: [],
         pending_data: [],
         pending: %{},
         seq: 0,
         joined: MapSet.new(),
         last_sent_us: nil,
         last_message_id: nil,
         last_read_id: nil
       })}
    else
      {:error, reason} -> {:error, "transport_" <> reason_name(reason)}
      {:error, _conn, reason} -> {:error, "transport_" <> reason_name(reason)}
    end
  end

  @impl true
  def handle_cast(:sent, state),
    do: {:noreply, Map.put(state, :last_sent_us, System.monotonic_time(:microsecond))}

  @impl true
  def handle_info(:connect_timeout, %{stage: :ready} = state), do: {:noreply, state}
  def handle_info(:connect_timeout, state), do: fail(state, "connect_timeout")

  def handle_info(:heartbeat, %{stage: :ready} = state) do
    Process.send_after(self(), :heartbeat, @heartbeat_ms)
    {:noreply, push_frame(state, :heartbeat, fn ref -> Frame.heartbeat(ref) end)}
  end

  def handle_info(:read, %{stage: :ready} = state) do
    Process.send_after(self(), :read, @read_ms)

    if state.last_message_id && state.last_message_id != state.last_read_id do
      payload = %{"message_id" => state.last_message_id}
      state = send_room_event(state, :read, "receipt:read", payload)
      {:noreply, %{state | last_read_id: state.last_message_id}}
    else
      {:noreply, state}
    end
  end

  def handle_info(:typing, %{stage: :ready} = state) do
    Process.send_after(self(), :typing, @typing_ms)

    if active_sender?(state),
      do: {:noreply, send_room_event(state, :typing, "typing", %{"typing" => true})},
      else: {:noreply, state}
  end

  def handle_info({:send_failed, code}, state), do: closed(state, code)

  def handle_info(message, %{conn: conn} = state) do
    case Mint.WebSocket.stream(conn, message) do
      {:ok, conn, responses} ->
        handle_responses(%{state | conn: conn}, responses)

      {:error, conn, reason, _responses} ->
        closed(%{state | conn: conn}, "transport_" <> reason_name(reason))

      :unknown ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{stage: :ready}) do
    Metrics.incr(:connected, -1)
    :ok
  end

  def terminate(_reason, _state), do: :ok

  # -- upgrade and frames ------------------------------------------------------------------

  defp handle_responses(state, responses) do
    Enum.reduce_while(responses, {:noreply, state}, fn response, {:noreply, state} ->
      case handle_response(state, response) do
        {:noreply, _} = ok -> {:cont, ok}
        {:stop, _, _} = stop -> {:halt, stop}
      end
    end)
  end

  defp handle_response(%{stage: :upgrading, ref: ref} = state, {:status, ref, status}),
    do: {:noreply, %{state | status: status}}

  defp handle_response(%{stage: :upgrading, ref: ref} = state, {:headers, ref, headers}),
    do: {:noreply, %{state | resp_headers: headers}}

  defp handle_response(%{stage: :upgrading, ref: ref} = state, {:data, ref, data}),
    do: {:noreply, %{state | pending_data: [data | state.pending_data]}}

  defp handle_response(%{stage: :upgrading, ref: ref} = state, {:done, ref}) do
    case Mint.WebSocket.new(state.conn, ref, state.status, state.resp_headers) do
      {:ok, conn, websocket} ->
        state = %{state | conn: conn, websocket: websocket, stage: :joining}
        state = join_all(state)

        state.pending_data
        |> Enum.reverse()
        |> Enum.reduce_while({:noreply, state}, fn data, {:noreply, state} ->
          case handle_data(state, data) do
            {:noreply, _} = ok -> {:cont, ok}
            {:stop, _, _} = stop -> {:halt, stop}
          end
        end)

      {:error, conn, _reason} ->
        fail(%{state | conn: conn}, "upgrade_refused_#{state.status}")
    end
  end

  defp handle_response(%{websocket: websocket} = state, {:data, _ref, data})
       when not is_nil(websocket),
       do: handle_data(state, data)

  defp handle_response(state, {:error, _ref, reason}),
    do: closed(state, "transport_" <> reason_name(reason))

  defp handle_response(state, _other), do: {:noreply, state}

  defp handle_data(state, data) do
    case Mint.WebSocket.decode(state.websocket, data) do
      {:ok, websocket, frames} ->
        handle_frames(%{state | websocket: websocket}, frames)

      {:error, websocket, reason} ->
        closed(%{state | websocket: websocket}, "ws_" <> reason_name(reason))
    end
  end

  defp handle_frames(state, frames) do
    Enum.reduce_while(frames, {:noreply, state}, fn frame, {:noreply, state} ->
      case handle_ws_frame(state, frame) do
        {:noreply, _} = ok -> {:cont, ok}
        {:stop, _, _} = stop -> {:halt, stop}
      end
    end)
  end

  defp handle_ws_frame(state, {:text, text}) do
    case Frame.decode(text) do
      {:ok, frame} -> handle_frame(state, frame)
      {:error, _} -> {:noreply, state}
    end
  end

  defp handle_ws_frame(state, {:ping, data}), do: {:noreply, send_ws(state, {:pong, data})}
  defp handle_ws_frame(state, {:close, _code, _reason}), do: closed(state, "socket_closed")
  defp handle_ws_frame(state, _other), do: {:noreply, state}

  # -- Phoenix frames ------------------------------------------------------------------------

  defp join_all(%{args: %{user: user, activity: activity}} = state) do
    state
    |> join("inbox:" <> user.user_id, %{})
    |> join("presence:" <> user.user_id, %{"activity" => activity})
    |> join("room:" <> user.room_id, %{})
  end

  defp join(state, topic, payload) do
    state = next_ref(state)
    ref = Integer.to_string(state.seq)
    # The join ref is the ref of the join frame, as phoenix.js does.
    state = %{state | pending: Map.put(state.pending, ref, {:join, topic})}
    send_ws(state, {:text, Frame.encode(ref, ref, topic, "phx_join", payload)})
  end

  defp handle_frame(state, %{event: "phx_reply", ref: ref, payload: payload}) do
    {kind, pending} = Map.pop(state.pending, ref)
    state = %{state | pending: pending}

    case {kind, payload} do
      {nil, _} ->
        {:noreply, state}

      {{:join, topic}, %{"status" => "ok"}} ->
        joined(state, topic)

      {{:join, topic}, %{"status" => "error"} = reply} ->
        fail(state, "join_" <> code(reply) <> "_" <> topic_kind(topic))

      {_other, %{"status" => "error"} = reply} ->
        reply_error(state, reply)

      {_other, _ok} ->
        {:noreply, state}
    end
  end

  defp handle_frame(state, %{event: "room.event", payload: %{"type" => "message.created"} = e}),
    do: message_created(state, e)

  defp handle_frame(state, %{event: event}) when event in ["phx_close", "phx_error"],
    do: closed(state, event)

  defp handle_frame(state, _frame), do: {:noreply, state}

  defp message_created(state, event) do
    arrival_us = System.monotonic_time(:microsecond)
    %{user: user} = state.args

    if event["actor_id"] != user.user_id do
      cmid = get_in(event, ["payload", "client_message_id"])
      if is_binary(cmid), do: Metrics.record_arrival(cmid, user.user_id, arrival_us)

      message_id = event["message_id"]

      state =
        send_room_event(state, :delivered, "receipt:delivered", %{"message_id" => message_id})

      {:noreply, %{state | last_message_id: message_id}}
    else
      {:noreply, state}
    end
  end

  defp joined(state, topic) do
    joined = MapSet.put(state.joined, topic)
    state = %{state | joined: joined}

    if MapSet.size(joined) == 3 and state.stage == :joining do
      Metrics.incr(:ready)
      Metrics.incr(:connected)
      jitter = fn period -> :rand.uniform(period) end
      Process.send_after(self(), :heartbeat, jitter.(@heartbeat_ms))
      Process.send_after(self(), :read, jitter.(@read_ms))
      Process.send_after(self(), :typing, jitter.(@typing_ms))
      {:noreply, %{state | stage: :ready}}
    else
      {:noreply, state}
    end
  end

  defp reply_error(state, reply) do
    Metrics.error(code(reply))
    {:noreply, state}
  end

  defp code(%{"response" => %{"code" => code}}) when is_binary(code), do: code
  defp code(_reply), do: "unknown_error"

  defp topic_kind(topic), do: topic |> String.split(":", parts: 2) |> hd()

  defp active_sender?(%{last_sent_us: nil}), do: false

  defp active_sender?(%{last_sent_us: at}),
    do: System.monotonic_time(:microsecond) - at <= @active_sender_us

  defp send_room_event(state, kind, event, payload) do
    topic = "room:" <> state.args.user.room_id

    push_frame(state, kind, fn ref ->
      Frame.encode(room_join_ref(state), ref, topic, event, payload)
    end)
  end

  # The room join was the third join, so its ref is "3".
  defp room_join_ref(_state), do: "3"

  defp push_frame(state, kind, build) do
    Metrics.incr(counter(kind))
    state = next_ref(state)
    ref = Integer.to_string(state.seq)
    state = %{state | pending: Map.put(state.pending, ref, kind)}
    send_ws(state, {:text, build.(ref)})
  end

  @doc false
  @spec counter(atom()) :: atom()
  def counter(:heartbeat), do: :sent_heartbeat
  def counter(:delivered), do: :sent_delivered
  def counter(:read), do: :sent_read
  def counter(:typing), do: :sent_typing

  defp next_ref(state), do: %{state | seq: state.seq + 1}

  defp send_ws(%{stage: stage} = state, frame) when stage in [:joining, :ready] do
    with {:ok, websocket, data} <- Mint.WebSocket.encode(state.websocket, frame),
         {:ok, conn} <- Mint.WebSocket.stream_request_body(state.conn, state.ref, data) do
      %{state | websocket: websocket, conn: conn}
    else
      {:error, %Mint.WebSocket{} = websocket, _reason} ->
        send(self(), {:send_failed, "ws_encode"})
        %{state | websocket: websocket}

      {:error, conn, _reason} ->
        send(self(), {:send_failed, "transport_send"})
        %{state | conn: conn}
    end
  end

  # -- ending ------------------------------------------------------------------------------

  defp fail(state, code) do
    unless Metrics.stopping?(), do: Metrics.error(code)
    if state.stage != :ready, do: Metrics.incr(:failed)
    {:stop, :normal, %{state | stage: :failed}}
  end

  defp closed(state, code) do
    if state.stage == :ready do
      unless Metrics.stopping?(), do: Metrics.error(code)
      {:stop, :normal, state}
    else
      fail(state, code)
    end
  end

  defp reason_name(reason) when is_atom(reason), do: Atom.to_string(reason)

  defp reason_name(reason),
    do: reason |> inspect() |> String.replace(~r/[^a-z0-9_]+/i, "_") |> String.trim("_")
end
