defmodule Narada.StorageTest do
  use ExUnit.Case, async: false

  alias Narada.Storage

  describe "with no adapter" do
    setup do
      previous = Application.get_env(:narada, Storage)
      Application.put_env(:narada, Storage, adapter: nil)
      on_exit(fn -> Application.put_env(:narada, Storage, previous) end)
    end

    test "every call returns storage_not_configured" do
      refute Storage.configured?()

      assert {:error, :storage_not_configured} =
               Storage.presign_put("k", %{content_type: "a/b", size_bytes: 1, md5_b64: "x"}, 60)

      assert {:error, :storage_not_configured} =
               Storage.presign_get("k", %{filename: "a", content_type: "a/b"}, 60)

      assert {:error, :storage_not_configured} = Storage.head("k")
      assert {:error, :storage_not_configured} = Storage.delete("k")
    end
  end

  describe "content_disposition/2" do
    test "inline for image, video and audio, attachment otherwise" do
      for type <-
            ~w(image/jpeg image/png image/webp image/gif image/heic image/heif) ++
              ["video/mp4", "video/x-custom", "audio/ogg", "audio/x-custom"] do
        assert "inline; " <> _ = Storage.content_disposition("a.bin", type)
      end

      for type <- [
            "application/pdf",
            "text/html",
            "application/octet-stream",
            "image/svg+xml",
            "image/x-custom"
          ] do
        assert "attachment; " <> _ = Storage.content_disposition("a.bin", type)
      end
    end

    test "carries an ASCII fallback and an RFC 5987 filename" do
      assert Storage.content_disposition("résumé \"v2\".pdf", "application/pdf") ==
               "attachment; filename=\"r_sum_ _v2_.pdf\"; filename*=UTF-8''r%C3%A9sum%C3%A9%20%22v2%22.pdf"
    end
  end
end
