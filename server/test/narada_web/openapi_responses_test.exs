defmodule NaradaWeb.OpenApiResponsesTest do
  @moduledoc """
  Drives every operation of both OpenAPI files through the router and checks each response
  against what the file documents for that operation and status: the status is listed, and the
  body validates against the schema the response names. Afterwards it asserts that every
  documented success response, and the 401, 403 and 503 answers of the authentication layer,
  were produced by a request here.

  Other documented error responses are checked against the error catalog by
  `OpenApiCoverageTest` and by the controller tests of each route.
  """
  use NaradaWeb.ConnCase, async: false
  use Oban.Testing, repo: Narada.Repo

  alias Narada.Attachments.DeletionWorker
  alias Narada.Storage.Memory
  alias Narada.{TestEnv, TestToken}

  @methods ~w(get put post patch delete)
  @specs [
    client: {"openapi.yaml", "/api/v1"},
    admin: {"openapi-admin.yaml", "/admin/v1"}
  ]

  setup_all do
    {:ok, _} = Application.ensure_all_started(:yaml_elixir)

    operations =
      for {name, {file, prefix}} <- @specs,
          document = YamlElixir.read_from_file!(Path.expand("../../../docs/#{file}", __DIR__)),
          {path, item} <- document["paths"],
          {method, operation} <- item,
          method in @methods,
          into: %{} do
        {{method, prefix <> path}, {operation, name}}
      end

    %{operations: operations}
  end

  defp uuid, do: Ecto.UUID.generate()

  defp authed(conn, user_id),
    do: put_req_header(conn, "authorization", "Bearer #{TestToken.sign(user_id)}")

  defp admin(conn), do: put_req_header(conn, "authorization", "Bearer test-admin-key")

  # Sends the request, checks the response against the documentation and returns the decoded
  # body (or nil when there is none).
  defp call(ctx, conn, method, template, opts \\ []) do
    path =
      opts
      |> Keyword.get(:path, %{})
      |> Enum.reduce(template, fn {key, value}, acc ->
        String.replace(acc, "{#{key}}", URI.encode(to_string(value), &URI.char_unreserved?/1))
      end)

    path =
      case Keyword.get(opts, :query) do
        nil -> path
        query -> path <> "?" <> URI.encode_query(query)
      end

    conn = dispatch(conn, @endpoint, String.upcase(method), path, Keyword.get(opts, :params))
    {operation, _name} = Map.fetch!(ctx.operations, {method, template})
    id = operation["operationId"]

    response =
      operation["responses"][Integer.to_string(conn.status)] ||
        flunk("#{id} answered #{conn.status}, which its responses do not list: #{conn.resp_body}")

    body = check_body(conn, response, id)
    Process.put({:seen, id, conn.status}, true)
    body
  end

  defp check_body(conn, %{"content" => %{"application/json" => %{"schema" => schema}}}, id) do
    body = Jason.decode!(conn.resp_body)
    check_schema_of(body, schema, id)
    assert_wire_timestamps(body, except: ["payload"])
    body
  end

  defp check_body(conn, response, id) do
    assert is_nil(response["content"]), "#{id}: unexpected content definition"
    assert conn.resp_body == "", "#{id}: expected an empty body, got #{conn.resp_body}"
    nil
  end

  defp check_schema_of(body, %{"$ref" => "#/components/schemas/ErrorResponse"}, _id) do
    assert Map.keys(body) == ["error"]
    assert_schema(body["error"], "Error")
  end

  defp check_schema_of(body, %{"$ref" => "#/components/schemas/" <> name}, _id),
    do: assert_schema(body, name)

  defp check_schema_of(body, %{"properties" => %{"data" => data}, "required" => ["data"]}, id) do
    assert Map.keys(body) == ["data"], "#{id}: a success body is {data: ...}"

    case data do
      %{"$ref" => "#/components/schemas/" <> name} ->
        assert_schema(body["data"], name)

      %{"type" => "array", "items" => %{"$ref" => "#/components/schemas/" <> name}} ->
        assert is_list(body["data"])
        Enum.each(body["data"], &assert_schema(&1, name))
    end
  end

  defp seen, do: for({{:seen, id, status}, true} <- Process.get(), do: {id, status})

  test "every operation answers as its file documents", ctx do
    alice = uuid()
    bob = uuid()
    room = group_room_fixture(alice, [bob])
    conn = build_conn()
    as_alice = authed(conn, alice)
    as_bob = authed(conn, bob)
    room_path = %{room_id: room.id}

    # Server, devices and the socket ticket
    call(ctx, as_alice, "get", "/api/v1/server")

    device =
      call(ctx, as_alice, "put", "/api/v1/devices/current",
        params: %{"installation_id" => "spec-device", "platform" => "web"}
      )["data"]

    call(ctx, as_alice, "get", "/api/v1/devices")

    call(ctx, as_alice, "post", "/api/v1/socket-ticket", params: %{"device_id" => device["id"]})

    # Rooms and the inbox
    call(ctx, as_alice, "get", "/api/v1/inbox")
    call(ctx, as_alice, "get", "/api/v1/rooms/{room_id}", path: room_path)

    call(ctx, as_alice, "patch", "/api/v1/rooms/{room_id}/me",
      path: room_path,
      params: %{"notifications_muted" => true}
    )

    # Messages
    message =
      call(ctx, as_alice, "post", "/api/v1/rooms/{room_id}/messages",
        path: room_path,
        params: %{"client_message_id" => uuid(), "body" => "hello"}
      )["data"]

    second =
      call(ctx, as_alice, "post", "/api/v1/rooms/{room_id}/messages",
        path: room_path,
        params: %{"client_message_id" => uuid(), "body" => "second"}
      )["data"]

    message_path = %{room_id: room.id, message_id: message["id"]}

    call(ctx, as_alice, "get", "/api/v1/rooms/{room_id}/history", path: room_path)

    call(ctx, as_alice, "get", "/api/v1/rooms/{room_id}/events",
      path: room_path,
      query: %{"after_sequence" => 0}
    )

    call(ctx, as_alice, "get", "/api/v1/rooms/{room_id}/search",
      path: room_path,
      query: %{"q" => "hello", "around_message_id" => message["id"]}
    )

    edited =
      call(ctx, as_alice, "patch", "/api/v1/rooms/{room_id}/messages/{message_id}",
        path: message_path,
        params: %{
          "operation_id" => uuid(),
          "expected_revision" => message["revision"],
          "body" => "hello again"
        }
      )["data"]

    call(ctx, as_alice, "put", "/api/v1/rooms/{room_id}/messages/{message_id}/reaction",
      path: message_path,
      params: %{"operation_id" => uuid(), "emoji" => "👍", "present" => true}
    )

    call(ctx, as_alice, "delete", "/api/v1/rooms/{room_id}/messages/{message_id}",
      path: %{room_id: room.id, message_id: second["id"]},
      params: %{"operation_id" => uuid(), "expected_revision" => second["revision"]}
    )

    call(ctx, as_alice, "patch", "/api/v1/devices/current/checkpoints",
      params: %{
        "installation_id" => "spec-device",
        "delivered_room_sequences" => [%{"room_id" => room.id, "sequence" => edited["sequence"]}]
      }
    )

    # Reading, reporting, users and sync
    call(ctx, as_bob, "post", "/api/v1/rooms/{room_id}/read",
      path: room_path,
      params: %{"message_id" => message["id"]}
    )

    call(ctx, as_bob, "post", "/api/v1/messages/{message_id}/reports",
      path: %{message_id: message["id"]},
      params: %{"reason" => "spam"}
    )

    call(ctx, as_bob, "post", "/api/v1/rooms/{room_id}/messages/{message_id}/hide",
      path: message_path
    )

    call(ctx, as_alice, "get", "/api/v1/users", query: %{"ids" => "#{alice},#{bob}"})
    call(ctx, as_alice, "get", "/api/v1/sync")

    # Uploads and attachments
    [allocation] =
      call(ctx, as_alice, "post", "/api/v1/rooms/{room_id}/uploads",
        path: room_path,
        params: %{"files" => [file_attrs()]}
      )["data"]

    :ok =
      Memory.put(
        "attachments/#{room.id}/#{allocation["id"]}",
        :binary.copy("a", 1_024),
        allocation["upload"]["headers"]["content-md5"]
      )

    call(ctx, as_alice, "post", "/api/v1/uploads/{upload_id}/complete",
      path: %{upload_id: allocation["id"]}
    )

    [attachment] =
      call(ctx, as_alice, "post", "/api/v1/messages/{message_id}/attachments",
        path: %{message_id: message["id"]},
        params: %{"upload_session_ids" => [allocation["id"]], "operation_id" => uuid()}
      )["data"]

    attachment_path = %{attachment_id: attachment["id"]}

    call(ctx, as_alice, "get", "/api/v1/attachments/{attachment_id}/download",
      path: attachment_path
    )

    call(ctx, as_alice, "delete", "/api/v1/attachments/{attachment_id}", path: attachment_path)

    assert {:ok, %{deletion_state: "deleted"}} =
             perform_job(DeletionWorker, %{attachment_id: attachment["id"]})

    call(ctx, as_alice, "delete", "/api/v1/attachments/{attachment_id}", path: attachment_path)

    # Leaving the inbox and the room
    call(ctx, as_bob, "post", "/api/v1/rooms/{room_id}/hide", path: room_path)

    call(ctx, as_alice, "delete", "/api/v1/rooms/{room_id}/members/{user_id}",
      path: %{room_id: room.id, user_id: bob}
    )

    # Error responses of the client API
    call(ctx, as_alice, "get", "/api/v1/rooms/{room_id}", path: %{room_id: uuid()})

    call(ctx, as_alice, "post", "/api/v1/rooms/{room_id}/messages",
      path: room_path,
      params: %{"client_message_id" => uuid(), "body" => "x", "type" => "system"}
    )

    call(ctx, as_alice, "patch", "/api/v1/rooms/{room_id}/messages/{message_id}",
      path: message_path,
      params: %{"operation_id" => uuid(), "expected_revision" => 1, "body" => "stale"}
    )

    call(ctx, as_alice, "get", "/api/v1/sync", query: %{"cursor" => "not-a-cursor"})

    call(ctx, as_alice, "delete", "/api/v1/devices/current",
      params: %{"installation_id" => "spec-device"}
    )

    exercise_admin(ctx, conn)
    exercise_authentication(ctx, conn)

    seen = MapSet.new(seen())

    expected =
      for {{_method, _path}, {operation, name}} <- ctx.operations,
          status <- Map.keys(operation["responses"]),
          String.starts_with?(status, "2") or status == "401" or
            (name == :client and status in ~w(403 503)),
          do: {operation["operationId"], String.to_integer(status)}

    missing = Enum.reject(expected, &MapSet.member?(seen, &1))

    assert missing == [],
           "documented responses no request produced: #{inspect(Enum.sort(missing))}"
  end

  defp exercise_admin(ctx, conn) do
    TestEnv.put(:admin, Keyword.put(Application.get_env(:narada, :admin), :token_mint, true))
    as_admin = admin(conn)
    key = "spec-#{System.unique_integer([:positive])}"

    room_params = %{
      "kind" => "group",
      "name" => "Spec",
      "members" => [%{"subject" => "spec-root", "role" => "admin"}, %{"subject" => "spec-pat"}]
    }

    room =
      call(ctx, as_admin, "put", "/admin/v1/rooms/by-key/{external_key}",
        path: %{external_key: key},
        params: room_params
      )["data"]

    call(ctx, as_admin, "put", "/admin/v1/rooms/by-key/{external_key}",
      path: %{external_key: key},
      params: %{"name" => "Spec 2"}
    )

    member_path = %{room_id: room["id"], subject: "spec-kim"}

    call(ctx, as_admin, "put", "/admin/v1/rooms/{room_id}/members/{subject}",
      path: member_path,
      params: %{"role" => "member"}
    )

    call(ctx, as_admin, "put", "/admin/v1/rooms/{room_id}/members/{subject}",
      path: member_path,
      params: %{"display_name" => "Kim"}
    )

    call(ctx, as_admin, "delete", "/admin/v1/rooms/{room_id}/members/{subject}",
      path: member_path,
      params: %{"reason" => "left the team"}
    )

    notice = %{"client_message_id" => uuid(), "body" => "Maintenance tonight"}

    for _ <- 1..2 do
      call(ctx, as_admin, "post", "/admin/v1/rooms/{room_id}/messages",
        path: %{room_id: room["id"]},
        params: notice
      )
    end

    call(ctx, as_admin, "post", "/admin/v1/users/{subject}/suspend", path: %{subject: "spec-pat"})

    call(ctx, as_admin, "post", "/admin/v1/users/{subject}/unsuspend",
      path: %{subject: "spec-pat"}
    )

    call(ctx, as_admin, "post", "/admin/v1/tokens", params: %{"subject" => "spec-token"})

    call(ctx, as_admin, "put", "/admin/v1/rooms/by-key/{external_key}",
      path: %{external_key: key},
      params: %{"kind" => "direct"}
    )
  end

  # Every operation without credentials, with a suspended user and with authentication turned
  # off. The request never reaches the controller, so any ids will do.
  defp exercise_authentication(ctx, conn) do
    suspended = uuid()
    suspended_token = TestToken.sign(suspended)
    {:ok, _} = Narada.Accounts.suspend(suspended)
    active_token = TestToken.sign(uuid())

    for {{method, template}, {_operation, name}} <- ctx.operations do
      path = placeholder_ids(template)
      call(ctx, conn, method, template, path: path)

      if name == :client,
        do: call(ctx, bearer(conn, suspended_token), method, template, path: path)
    end

    config = Application.get_env(:narada, Narada.Auth)
    TestEnv.put(Narada.Auth, Keyword.update!(config, :hs256, &Keyword.put(&1, :secret, "")))

    for {{method, template}, {_operation, :client}} <-
          Enum.filter(ctx.operations, &match?({_, {_, :client}}, &1)) do
      call(ctx, bearer(conn, active_token), method, template, path: placeholder_ids(template))
    end
  end

  defp bearer(conn, token), do: put_req_header(conn, "authorization", "Bearer #{token}")

  defp placeholder_ids(template),
    do: Map.new(Regex.scan(~r/\{(\w+)\}/, template), fn [_, key] -> {key, uuid()} end)
end
