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

  describe "validate_upload/2 with operator settings" do
    alias Narada.TestEnv

    test "the built-in list" do
      for type <- ~w(image/heic video/webm audio/wav text/plain application/zip) do
        assert :ok = Media.validate_upload(type, 10), type
      end

      assert {:error, :file_type_not_allowed} = Media.validate_upload("audio/m4a", 10)
      assert {:error, :file_type_not_allowed} = Media.validate_upload("image/svg+xml", 10)
    end

    test "a lowered cap is reported in the error" do
      TestEnv.put(:uploads, max_bytes: 100)
      assert :ok = Media.validate_upload("image/png", 100)
      assert {:error, {:file_too_large, 100}} = Media.validate_upload("image/png", 101)
      assert {:error, :invalid_size} = Media.validate_upload("image/png", 0)
    end

    test "a raised cap accepts larger files and still refuses larger ones" do
      TestEnv.put(:uploads, max_bytes: 104_857_600)
      assert :ok = Media.validate_upload("image/png", 26 * 1024 * 1024)

      assert {:error, {:file_too_large, 104_857_600}} =
               Media.validate_upload("image/png", 200 * 1024 * 1024)
    end

    test "a custom list refuses every other type" do
      TestEnv.put(:uploads, allowed_types: ["image/png", "application/x-custom"])
      assert :ok = Media.validate_upload("image/png", 10)
      assert :ok = Media.validate_upload("application/x-custom", 10)
      assert {:error, :file_type_not_allowed} = Media.validate_upload("application/pdf", 10)
    end

    test "* accepts any well-formed type and refuses a malformed one" do
      TestEnv.put(:uploads, allowed_types: ["*"])
      assert :ok = Media.validate_upload("application/x-custom", 10)
      assert :ok = Media.validate_upload("image/svg+xml", 10)

      for bad <- ["image/*", "text/plain; charset=utf-8", "Image/PNG", "png", "", "a/b/c", nil, 5] do
        assert {:error, :file_type_not_allowed} = Media.validate_upload(bad, 10), inspect(bad)
      end
    end
  end
end
