defmodule Narada.MessagePreviewTest do
  use ExUnit.Case, async: true

  alias Narada.Chat

  test "body text is the preview" do
    assert Chat.message_preview(%{type: "text", body: "hey there"}) == "hey there"
  end

  test "body text wins for every message type" do
    for type <- ~w(text system custom attachment image file audio) do
      assert Chat.message_preview(%{type: type, body: "look at this"}) == "look at this"
    end
  end

  test "string keys are read too" do
    assert Chat.message_preview(%{"type" => "text", "body" => "hello"}) == "hello"
  end

  test "body is trimmed and cut to 120 characters" do
    assert Chat.message_preview(%{type: "text", body: "  padded \n"}) == "padded"

    long = String.duplicate("a", 200)
    assert Chat.message_preview(%{type: "text", body: long}) == String.duplicate("a", 120)
  end

  test "a blank body falls back to the type label" do
    assert Chat.message_preview(%{type: "image", body: "  "}) == "Photo"
    assert Chat.message_preview(%{type: "file", body: nil}) == "Document"
    assert Chat.message_preview(%{type: "audio", body: ""}) == "Voice message"
    assert Chat.message_preview(%{type: "attachment"}) == "Attachment"
    assert Chat.message_preview(%{type: "custom", body: ""}) == "Message"
    assert Chat.message_preview(%{type: "system", body: ""}) == "Message"
  end

  test "an unknown type falls back to Message" do
    assert Chat.message_preview(%{type: "poll", body: ""}) == "Message"
    assert Chat.message_preview(%{}) == "Message"
  end

  test "custom payload keys do not affect the preview" do
    assert Chat.message_preview(%{
             type: "custom",
             body: "",
             custom: %{"message_type" => "sticker", "type" => "gif", "address" => "1 Main St"}
           }) == "Message"

    assert Chat.message_preview(%{
             type: "image",
             body: "",
             custom: %{"name" => "scan.jpg"}
           }) == "Photo"
  end

  test "a system notice has no author in the inbox preview" do
    assert Chat.preview_sender_id(%{
             type: "system",
             sender_id: Narada.Accounts.system_user_id(),
             custom: %{}
           }) == nil
  end

  test "an ordinary message keeps its sender" do
    assert Chat.preview_sender_id(%{type: "text", sender_id: "user-1", custom: %{}}) ==
             "user-1"
  end
end
