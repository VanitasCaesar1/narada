defmodule Narada.MessagePreviewTest do
  use ExUnit.Case, async: true

  alias Narada.Chat

  test "audio filename body becomes Voice message" do
    assert Chat.message_preview(%{
             type: "audio",
             body: "voice_1710000000.m4a",
             custom: %{"name" => "voice_1710000000.m4a"}
           }) == "Voice message"
  end

  test "image filename body becomes Photo" do
    assert Chat.message_preview(%{
             type: "image",
             body: "photo_1710000000.jpg",
             custom: %{"name" => "photo_1710000000.jpg"}
           }) == "Photo"
  end

  test "image real caption is kept" do
    assert Chat.message_preview(%{
             type: "image",
             body: "look at this",
             custom: %{"name" => "photo_1.jpg"}
           }) == "look at this"
  end

  test "empty audio body uses Voice message" do
    assert Chat.message_preview(%{type: "audio", body: "", custom: %{}}) == "Voice message"
  end

  test "plain text uses body" do
    assert Chat.message_preview(%{type: "text", body: "hey there"}) == "hey there"
  end

  test "file without caption shows document name" do
    assert Chat.message_preview(%{
             type: "file",
             body: "report.pdf",
             custom: %{"name" => "report.pdf"}
           }) == "report.pdf"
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
