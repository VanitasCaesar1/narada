defmodule Narada.PresenceTest do
  use Narada.DataCase, async: false

  alias Narada.Presence

  setup do
    on_exit(fn -> :sys.get_state(Narada.Presence.Dispatcher) end)
  end

  describe "intent persistence" do
    test "fetches defaults, upserts with optimistic versions, and batch fetches" do
      user_id = Ecto.UUID.generate()
      other_id = Ecto.UUID.generate()

      assert {:ok, %{intent: "online", version: 0}} = Presence.fetch_intent(user_id)
      assert {:ok, %{intent: "dnd", version: 1}} = Presence.upsert_intent(user_id, "dnd", 0)

      assert {:error, {:version_conflict, "dnd", 1}} =
               Presence.upsert_intent(user_id, "idle", 0)

      assert {:ok, %{intent: "idle", version: 2}} = Presence.upsert_intent(user_id, "idle", 1)

      assert {:ok, intents} = Presence.fetch_intents([user_id, other_id])
      assert intents[user_id].intent == "idle"
      assert intents[user_id].version == 2
      assert intents[other_id].intent == "online"
      assert intents[other_id].version == 0
    end

    test "rejects invalid intent, version, and user id" do
      user_id = Ecto.UUID.generate()

      assert {:error, :invalid_intent} = Presence.upsert_intent(user_id, "busy", 0)
      assert {:error, :invalid_version} = Presence.upsert_intent(user_id, "online", -1)
      assert {:error, :invalid_user_id} = Presence.fetch_intent("not-a-uuid")
    end
  end

  describe "aggregate/2" do
    test "combines account intent and multiple device activity metas" do
      assert Presence.aggregate("online", []) == "offline"
      assert Presence.aggregate("offline", [%{activity: "active"}]) == "offline"
      assert Presence.aggregate("dnd", [%{activity: "active"}]) == "dnd"
      assert Presence.aggregate("idle", [%{activity: "active"}]) == "idle"

      assert Presence.aggregate("online", [%{activity: "idle"}, %{activity: "active"}]) ==
               "online"

      assert Presence.aggregate("online", [%{activity: "idle"}, %{activity: "idle"}]) == "idle"
    end
  end
end
