defmodule Narada.NotificationsTest do
  use Narada.DataCase, async: false
  alias Narada.Chat.MessageParams.Send
  use Oban.Testing, repo: Narada.Repo

  alias Narada.{Chat, Presence, Push}
  alias Narada.Chat.MessageNotificationWorker

  setup do
    previous_adapter = Application.get_env(:narada, :push_adapter)
    Application.put_env(:narada, :push_adapter, Narada.PushStub)

    on_exit(fn ->
      if previous_adapter,
        do: Application.put_env(:narada, :push_adapter, previous_adapter),
        else: Application.delete_env(:narada, :push_adapter)
    end)

    u1 = Ecto.UUID.generate()
    u2 = Ecto.UUID.generate()

    room =
      room_fixture(%{kind: "direct"}, [
        %{
          user_id: u1,
          role: "member",
          display_name: "Alex Sender",
          avatar_url: "https://cdn.test/alex.png"
        },
        %{user_id: u2, role: "member", display_name: "Sam Receiver"}
      ])

    %{room: room, u1: u1, u2: u2, previous_adapter: previous_adapter}
  end

  describe "transactional delivery" do
    test "no job is enqueued under the Noop adapter", %{room: room, u1: u1} do
      Application.put_env(:narada, :push_adapter, Narada.Push.Noop)

      assert {:ok, _message} = Chat.send_message(room.id, u1, %Send{body: "hi"})

      assert all_enqueued(worker: MessageNotificationWorker) == []
    end

    test "send enqueues one deterministic job per recipient and silent skips", context do
      %{room: room, u1: u1, u2: u2} = context
      assert {:ok, message} = Chat.send_message(room.id, u1, %Send{body: "hi"})

      event_key = Chat.notification_event_key(message.id, u2)

      assert_enqueued(
        worker: MessageNotificationWorker,
        args: %{message_id: message.id, recipient_id: u2, event_key: event_key}
      )

      refute_received {:push_deliver, _notification}
      job_count = Repo.aggregate(Oban.Job, :count)

      assert {:ok, _, :created} =
               Chat.send_server_message(room, Narada.Accounts.system_user_id(), %Send{
                 body: "sys",
                 silent: true,
                 type: "system"
               })

      assert Repo.aggregate(Oban.Job, :count) == job_count
    end

    test "worker delivers a none-preview notification", context do
      %{room: room, u1: u1, u2: u2} = context
      assert {:ok, message} = Chat.send_message(room.id, u1, %Send{body: "See you tomorrow"})

      assert {:ok, :delivered} = perform_message_job(message, u2)
      assert_received {:push_deliver, %Push.Notification{} = notification}

      assert notification.recipient_id == u2
      assert notification.room_id == room.id
      assert notification.message_id == message.id
      assert notification.title == "New message"
      assert notification.body == ""
      assert notification.collapse_key == room.id
      assert notification.idempotency_key == "chat-message:v1:#{message.id}:#{u2}"

      assert notification.data == %{
               "room_id" => room.id,
               "message_id" => message.id,
               "kind" => "direct"
             }

      refute inspect(notification) =~ "See you tomorrow"
    end

    test "the preview body is empty whatever the message says", context do
      %{room: room, u1: u1, u2: u2} = context
      assert {:ok, message} = Chat.send_message(room.id, u1, %Send{body: "secret words"})
      assert {:ok, :delivered} = perform_message_job(message, u2)
      assert_received {:push_deliver, %Push.Notification{body: "", title: "New message"}}
    end

    test "a recipient in DND gets no delivery", context do
      %{room: room, u1: u1, u2: u2} = context
      assert {:ok, _} = Presence.upsert_intent(u2, "dnd", 0)
      assert {:ok, message} = Chat.send_message(room.id, u1, %Send{body: "quiet please"})

      assert {:ok, :skipped} = perform_message_job(message, u2)
      refute_received {:push_deliver, _notification}
    end

    test "Noop is the default adapter", %{previous_adapter: previous_adapter} do
      assert previous_adapter == Narada.Push.Noop

      notification = %Push.Notification{
        recipient_id: Ecto.UUID.generate(),
        room_id: Ecto.UUID.generate(),
        message_id: Ecto.UUID.generate(),
        idempotency_key: "key"
      }

      assert :ok = Push.Noop.deliver(notification)
    end
  end

  describe "fresh suppression" do
    test "room mute suppresses at execution time", %{room: room, u1: u1, u2: u2} do
      assert {:ok, message} = Chat.send_message(room.id, u1, %Send{body: "muted later"})
      member = Chat.get_member(room.id, u2)

      assert {:ok, _} =
               member
               |> Narada.Chat.RoomMember.changeset(%{notifications_muted: true})
               |> Repo.update()

      assert {:cancel, "stale_or_ineligible"} = perform_message_job(message, u2)
      refute_received {:push_deliver, _notification}
    end

    test "read and deleted messages are suppressed", %{u1: u1, u2: u2} do
      dm = direct_room_fixture(u1, u2)

      assert {:ok, read_message} = Chat.send_message(dm.id, u1, %Send{body: "read first"})
      assert {:ok, _receipt} = Chat.mark_read(read_message.id, u2, dm.id)
      assert {:cancel, "stale_or_ineligible"} = perform_message_job(read_message, u2)

      assert {:ok, deleted_message} = Chat.send_message(dm.id, u1, %Send{body: "delete first"})
      assert {:ok, _deleted} = delete_message(deleted_message.id, u1, dm.id)
      assert {:cancel, "stale_or_ineligible"} = perform_message_job(deleted_message, u2)

      refute_received {:push_deliver, _notification}
    end

    test "removed members are suppressed", %{u1: u1, u2: u2} do
      group = group_room_fixture(u1, [u2])

      assert {:ok, message} = Chat.send_message(group.id, u1, %Send{body: "removed later"})
      assert {:ok, _member} = Chat.remove_member(group.id, u1, u2)
      assert {:cancel, "stale_or_ineligible"} = perform_message_job(message, u2)
      refute_received {:push_deliver, _notification}
    end
  end

  defp perform_message_job(message, recipient_id) do
    perform_job(MessageNotificationWorker, %{
      message_id: message.id,
      recipient_id: recipient_id,
      event_key: Chat.notification_event_key(message.id, recipient_id)
    })
  end
end
