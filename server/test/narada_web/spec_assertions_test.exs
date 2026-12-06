defmodule NaradaWeb.SpecAssertionsTest do
  use ExUnit.Case, async: true

  import NaradaWeb.SpecAssertions

  @components ~w(AdminMember Error ErrorDetails Message MessageAttachment Member Room Receipt Watermark ReadState Device
                 Attachment Report RoomJoinReply RoomEvent Policy User MemberPreferences
                 DeliveredRoomSequence DeviceCheckpoint InboxPage HistoryPage EventsPage Removal
                 SyncPage MessageCreatedPayload MessageEditedPayload MessageDeletedPayload
                 ReactionAddedPayload ReactionRemovedPayload AttachmentAttachedPayload
                 AttachmentDeletedPayload MembershipJoinedPayload MembershipUpdatedPayload
                 MembershipProfileUpdatedPayload MembershipLeftPayload RoomUpdatedPayload
                 TypingEvent ReceiptDelivered ReceiptRead InboxUpdated InboxRemoved PresenceStatus
                 PresenceUpdated PresenceJoinReply PresenceQueryReply PresenceIntentReply
                 PresenceActivityReply ServerInfo
                 AllocateUploadsRequest AttachUploadsRequest AttachmentDeletion AttachmentDownload CreateMessageRequest
                 DeleteMessageRequest EditMessageRequest ErrorResponse HideResult MarkReadRequest
                 MintTokenRequest PutMemberRequest ReactionResult RegisterDeviceRequest RemoveMemberRequest
                 ReportRequest RevokeDeviceRequest RoomAdmin SearchPage SendMessageRequest
                 SetReactionRequest SocketTicket SocketTicketRequest TokenResult UpdatePreferencesRequest
                 UploadAllocation UploadComplete UploadFile UploadTarget UpsertRoomRequest
                 UserStatus)

  # Request bodies whose every field is optional accept an empty object.
  @all_optional ~w(ErrorDetails ReportRequest PutMemberRequest RemoveMemberRequest UpsertRoomRequest)

  test "every component builds into its own validator key" do
    assert component_names() == Enum.sort(@components)
  end

  test "a known-bad value fails every component that has required fields" do
    for name <- component_names() -- @all_optional do
      assert {:error, _} = check_schema(%{}, name), "#{name} accepted an empty object"
    end

    assert {:error, _} = check_schema(%{"fields" => "not a list"}, "ErrorDetails")
  end

  test "component $refs inside the YAML are resolved" do
    error = %{
      "code" => "invalid_request",
      "message" => "The request is malformed.",
      "status" => 400,
      "details" => %{}
    }

    assert :ok = check_schema(error, "Error")

    assert {:error, _} =
             check_schema(%{error | "details" => %{"fields" => [%{"field" => "x"}]}}, "Error")

    assert {:error, _} = check_schema(%{error | "details" => "no"}, "Error")
  end

  test "timestamps need six fractional digits and Z" do
    receipt = %{
      "room_id" => Ecto.UUID.generate(),
      "message_id" => Ecto.UUID.generate(),
      "user_id" => Ecto.UUID.generate(),
      "delivered_at" => "2026-12-01T09:30:00.123456Z",
      "read_at" => nil
    }

    assert :ok = check_schema(receipt, "Receipt")

    for bad <- [
          "2026-12-01T09:30:00Z",
          "2026-12-01T09:30:00.123Z",
          "2026-12-01T09:30:00.123456+00:00"
        ] do
      assert {:error, _} = check_schema(%{receipt | "delivered_at" => bad}, "Receipt")
    end

    assert {:error, _} = check_schema(%{receipt | "room_id" => "not-a-uuid"}, "Receipt")
    assert {:error, _} = check_schema(Map.delete(receipt, "read_at"), "Receipt")
  end

  test "assert_wire_timestamps rejects inserted_at and short timestamps" do
    assert :ok = assert_wire_timestamps(%{"created_at" => "2026-12-01T09:30:00.000000Z"})

    assert_raise ExUnit.AssertionError, fn ->
      assert_wire_timestamps(%{"data" => [%{"inserted_at" => "2026-12-01T09:30:00.000000Z"}]})
    end

    assert_raise ExUnit.AssertionError, fn ->
      assert_wire_timestamps(%{"expires_at" => "2026-12-01T09:30:00Z"})
    end

    assert :ok =
             assert_wire_timestamps(%{"payload" => %{"inserted_at" => "x"}}, except: ["payload"])
  end
end
