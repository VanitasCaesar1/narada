defmodule NaradaWeb.MessageParamsTest do
  use ExUnit.Case, async: true

  alias Narada.Chat.MessageParams.{Delete, Edit, Reaction, Send}
  alias NaradaWeb.MessageParams

  @id "aaaaaaaa-1111-4111-8111-111111111111"
  @other "22222222-2222-4222-8222-222222222222"

  describe "send/1" do
    test "fills the defaults of an absent field" do
      assert {:ok, %Send{} = params} = MessageParams.send(%{"client_message_id" => @id})

      assert params == %Send{
               client_message_id: @id,
               body: nil,
               type: "text",
               custom: %{},
               silent: false,
               reply_to_id: nil,
               attachments: []
             }
    end

    test "reads every field and ignores unknown keys" do
      assert {:ok, params} =
               MessageParams.send(%{
                 "client_message_id" => @id,
                 "body" => "hi",
                 "type" => "custom",
                 "custom" => %{"a" => 1},
                 "silent" => true,
                 "reply_to_id" => @other,
                 "room_id" => "from the path",
                 "extra" => 1
               })

      assert %Send{body: "hi", type: "custom", custom: %{"a" => 1}, silent: true} = params
      assert params.reply_to_id == @other
    end

    test "names the reason of each bad input" do
      ok = %{"client_message_id" => @id}

      for {input, reason} <- [
            {[], :invalid_payload},
            {"x", :invalid_payload},
            {%{}, :invalid_operation_id},
            {%{"client_message_id" => "nope"}, :invalid_operation_id},
            {%{"client_message_id" => String.upcase(@id)}, :invalid_operation_id},
            {Map.put(ok, "body", 3), :invalid_payload},
            {Map.put(ok, "body", nil), :invalid_payload},
            {Map.put(ok, "type", 1), :invalid_payload},
            {Map.put(ok, "custom", []), :invalid_payload},
            {Map.put(ok, "custom", "{}"), :invalid_payload},
            {Map.put(ok, "silent", "false"), :invalid_silent},
            {Map.put(ok, "silent", 0), :invalid_silent},
            {Map.put(ok, "silent", nil), :invalid_silent},
            {Map.put(ok, "reply_to_id", "x"), :invalid_reply},
            {Map.put(ok, "reply_to_id", nil), :invalid_reply}
          ] do
        assert {:error, ^reason} = MessageParams.send(input), inspect(input)
      end
    end
  end

  describe "send/1 attachments" do
    @first "33333333-3333-4333-8333-333333333333"
    @second "44444444-4444-4444-8444-444444444444"

    test "reads up to ten distinct ids in client order" do
      ids =
        for n <- 1..10,
            do: "00000000-0000-4000-8000-0000000000#{String.pad_leading("#{n}", 2, "0")}"

      assert {:ok, %Send{attachments: [@second, @first]}} =
               MessageParams.send(%{
                 "client_message_id" => @id,
                 "attachments" => [@second, @first]
               })

      assert {:ok, %Send{attachments: ^ids}} =
               MessageParams.send(%{"client_message_id" => @id, "attachments" => ids})

      assert {:ok, %Send{attachments: []}} =
               MessageParams.send(%{"client_message_id" => @id, "attachments" => []})
    end

    test "names the reason of each bad list" do
      ok = %{"client_message_id" => @id}

      eleven =
        for n <- 1..11,
            do: "00000000-0000-4000-8000-0000000000#{String.pad_leading("#{n}", 2, "0")}"

      for {value, reason} <- [
            {eleven, :too_many_attachments},
            {[@first, @first], :invalid_upload_ids},
            {[@first, "nope"], :invalid_upload_ids},
            {["AAAAAAAA-3333-4333-8333-333333333333"], :invalid_upload_ids},
            {[1], :invalid_upload_ids},
            {@first, :invalid_upload_ids},
            {nil, :invalid_upload_ids},
            {%{}, :invalid_upload_ids}
          ] do
        assert {:error, ^reason} = MessageParams.send(Map.put(ok, "attachments", value)),
               inspect(value)
      end
    end
  end

  describe "edit/2 and delete/2" do
    @edit %{"operation_id" => @id, "expected_revision" => 3, "body" => "x"}

    test "build the structs with the given message id" do
      assert {:ok, %Edit{operation_id: @id, message_id: @other, expected_revision: 3, body: "x"}} =
               MessageParams.edit(@edit, @other)

      assert {:ok, %Delete{operation_id: @id, message_id: @other, expected_revision: 3}} =
               MessageParams.delete(@edit, @other)
    end

    test "refuse a missing or malformed id and revision, on both" do
      for {input, reason} <- [
            {Map.delete(@edit, "operation_id"), :invalid_operation_id},
            {Map.put(@edit, "operation_id", "x"), :invalid_operation_id},
            {Map.delete(@edit, "expected_revision"), :invalid_expected_revision},
            {Map.put(@edit, "expected_revision", "3"), :invalid_expected_revision},
            {Map.put(@edit, "expected_revision", 0), :invalid_expected_revision},
            {Map.put(@edit, "expected_revision", 3.0), :invalid_expected_revision},
            {Map.put(@edit, "expected_revision", nil), :invalid_expected_revision}
          ] do
        assert {:error, ^reason} = MessageParams.edit(input, @other), inspect(input)
        assert {:error, ^reason} = MessageParams.delete(input, @other), inspect(input)
      end

      assert {:error, :invalid_payload} = MessageParams.edit(Map.delete(@edit, "body"), @other)
      assert {:error, :invalid_payload} = MessageParams.edit(Map.put(@edit, "body", 1), @other)
      assert {:error, :invalid_payload} = MessageParams.edit([], @other)
      assert {:error, :invalid_payload} = MessageParams.delete([], @other)
    end
  end

  describe "reaction/2" do
    @reaction %{"operation_id" => @id, "emoji" => "👍", "present" => false}

    test "builds the struct" do
      assert {:ok, %Reaction{operation_id: @id, message_id: @other, emoji: "👍", present: false}} =
               MessageParams.reaction(@reaction, @other)
    end

    test "names the reason of each bad input" do
      for {input, reason} <- [
            {Map.delete(@reaction, "operation_id"), :invalid_operation_id},
            {Map.delete(@reaction, "emoji"), :invalid_reaction},
            {Map.put(@reaction, "emoji", ""), :invalid_reaction},
            {Map.put(@reaction, "emoji", 1), :invalid_reaction},
            {Map.delete(@reaction, "present"), :invalid_payload},
            {Map.put(@reaction, "present", "true"), :invalid_payload},
            {[], :invalid_payload}
          ] do
        assert {:error, ^reason} = MessageParams.reaction(input, @other), inspect(input)
      end
    end
  end
end
