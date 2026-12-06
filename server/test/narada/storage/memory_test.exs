defmodule Narada.Storage.MemoryTest do
  use Narada.DataCase, async: true

  alias Narada.Storage
  alias Narada.Storage.Memory

  defp key, do: "attachments/room/#{Ecto.UUID.generate()}"
  defp md5(body), do: Base.encode64(:crypto.hash(:md5, body))

  test "round trip: presign, put, head, delete" do
    key = key()
    body = "hello bytes"

    assert {:ok, %{url: url, headers: headers}} =
             Storage.presign_put(
               key,
               %{content_type: "image/png", size_bytes: 11, md5_b64: md5(body)},
               900
             )

    assert url =~ key
    assert headers["content-md5"] == md5(body)

    assert :ok = Memory.put(key, body, md5(body))
    assert {:ok, %{size: 11, content_type: "image/png"}} = Storage.head(key)
    assert :ok = Storage.delete(key)
    assert {:error, :object_missing} = Storage.head(key)
  end

  test "a wrong content-md5 is rejected and stores nothing" do
    key = key()
    assert {:error, :bad_digest} = Memory.put(key, "payload", md5("other"))
    assert {:error, :object_missing} = Storage.head(key)
  end

  test "head of a missing key is not_found and delete of a missing key is ok" do
    assert {:error, :object_missing} = Storage.head(key())
    assert :ok = Storage.delete(key())
  end

  test "stub_head returns the function result once" do
    key = key()
    Memory.stub_head(key, fn -> {:error, :timeout} end)
    assert {:error, :timeout} = Storage.head(key)
    assert {:error, :object_missing} = Storage.head(key)
  end

  test "head and delete raise inside a transaction; presign does not" do
    key = key()

    Repo.transaction(fn ->
      assert_raise RuntimeError, ~r/inside a database transaction/, fn -> Storage.head(key) end
      assert_raise RuntimeError, ~r/inside a database transaction/, fn -> Storage.delete(key) end

      assert {:ok, _} =
               Storage.presign_put(
                 key,
                 %{content_type: "image/png", size_bytes: 1, md5_b64: md5("x")},
                 60
               )

      assert {:ok, _} =
               Storage.presign_get(key, %{filename: "a.png", content_type: "image/png"}, 60)
    end)
  end
end
