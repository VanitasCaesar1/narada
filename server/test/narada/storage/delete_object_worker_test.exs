defmodule Narada.Storage.DeleteObjectWorkerTest do
  use Narada.DataCase, async: false
  use Oban.Testing, repo: Narada.Repo

  import ExUnit.CaptureLog

  alias Narada.Storage.{DeleteObjectWorker, Memory}

  defp key, do: "attachments/room/#{Ecto.UUID.generate()}"

  test "deletes the object" do
    key = key()
    body = "bytes"
    :ok = Memory.put(key, body, Base.encode64(:crypto.hash(:md5, body)))

    assert :ok = perform_job(DeleteObjectWorker, %{key: key})
    refute Memory.object(key)
  end

  test "a missing object counts as success" do
    assert :ok = perform_job(DeleteObjectWorker, %{key: key()})
  end

  test "a storage error retries" do
    key = key()
    Memory.stub_delete(key, fn -> {:error, :timeout} end)
    assert {:error, :storage_unavailable} = perform_job(DeleteObjectWorker, %{key: key})
    assert :ok = perform_job(DeleteObjectWorker, %{key: key})
  end

  test "allows up to 20 attempts" do
    changeset = DeleteObjectWorker.new(%{"key" => "k"})
    assert Ecto.Changeset.get_field(changeset, :max_attempts) == 20
  end

  test "a second job for the same key is not inserted" do
    key = key()
    assert {:ok, first} = %{"key" => key} |> DeleteObjectWorker.new() |> Oban.insert()
    assert {:ok, second} = %{"key" => key} |> DeleteObjectWorker.new() |> Oban.insert()
    assert second.conflict?
    assert second.id == first.id
    assert length(all_enqueued(worker: DeleteObjectWorker)) == 1
  end

  test "with storage nil the job cancels with a log line" do
    previous = Application.get_env(:narada, Narada.Storage)
    Application.put_env(:narada, Narada.Storage, adapter: nil, prefix: "")
    on_exit(fn -> Application.put_env(:narada, Narada.Storage, previous) end)

    {result, log} =
      with_log(fn -> perform_job(DeleteObjectWorker, %{key: key()}) end)

    assert {:cancel, "storage_not_configured"} = result
    assert log =~ "storage is not configured"
  end
end
