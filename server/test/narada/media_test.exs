defmodule Narada.MediaTest do
  use ExUnit.Case, async: false
  alias Narada.Media

  setup do
    previous = Application.get_env(:narada, :attachment_retention_days)

    on_exit(fn ->
      if previous do
        Application.put_env(:narada, :attachment_retention_days, previous)
      else
        Application.delete_env(:narada, :attachment_retention_days)
      end
    end)

    Application.put_env(:narada, :attachment_retention_days, nil)
    :ok
  end

  test "one prefix for every room; the key carries no filename" do
    assert Media.key_prefix() == "attachments/"
    session_id = Ecto.UUID.generate()
    assert Media.build_key("rid", session_id) == "attachments/rid/#{session_id}"
  end

  test "rejects bad mime; accepts voice" do
    assert {:error, :file_type_not_allowed} = Media.validate_upload("application/x-evil", 10)
    assert :ok = Media.validate_upload("audio/mpeg", 1000)
    assert :ok = Media.validate_upload("image/jpeg", 1000)
  end

  test "retention and expires_at come from config" do
    assert Media.retention() == "permanent"
    assert Media.expires_at() == nil

    Application.put_env(:narada, :attachment_retention_days, 7)
    assert Media.retention() == "expiring"

    before = DateTime.utc_now()
    exp = Media.expires_at()
    after_ = DateTime.utc_now() |> DateTime.add(7, :day)
    assert DateTime.compare(exp, before) == :gt
    assert DateTime.compare(exp, after_) != :gt
  end
end
