defmodule NaradaWeb.ReportControllerTest do
  use NaradaWeb.ConnCase, async: false
  alias Narada.Chat.MessageParams.Send

  alias Narada.Chat
  alias Narada.Reports.Report
  alias Narada.TestToken

  test "only a current room member can report a regular message", %{conn: conn} do
    sender_id = Ecto.UUID.generate()
    member_id = Ecto.UUID.generate()

    room = direct_room_fixture(sender_id, member_id)

    {:ok, message} = Chat.send_message(room.id, sender_id, %Send{body: "private report body"})

    member_conn =
      conn
      |> put_req_header("authorization", "Bearer #{TestToken.sign(member_id)}")
      |> post("/api/v1/messages/#{message.id}/reports", %{"reason" => "abuse"})

    report = assert_response(member_conn, 201, "Report")
    assert_wire_timestamps(report)

    assert %{"message_id" => message_id, "room_id" => room_id, "reporter_id" => reporter_id} =
             report

    assert message_id == message.id
    assert room_id == room.id
    assert reporter_id == member_id
    refute Map.has_key?(report, "content_type")
    refute Map.has_key?(report, "audit_metadata")
    refute Map.has_key?(report, "body_preview")
    report_id = report["id"]

    assert %Report{source_id: ^message_id, reporter_id: ^member_id} =
             Narada.Repo.get!(Report, report_id)

    outsider_conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{TestToken.sign(Ecto.UUID.generate())}")
      |> post("/api/v1/messages/#{message.id}/reports", %{"reason" => "abuse"})

    assert %{"error" => %{"code" => "message_not_found", "status" => 404}} =
             json_response(outsider_conn, 404)

    Chat.get_member(room.id, member_id) |> Narada.Repo.delete!()

    former_member_conn =
      build_conn()
      |> put_req_header("authorization", "Bearer #{TestToken.sign(member_id)}")
      |> post("/api/v1/messages/#{message.id}/reports", %{"reason" => "abuse"})

    assert %{"error" => %{"code" => "message_not_found", "status" => 404}} =
             json_response(former_member_conn, 404)
  end
end
