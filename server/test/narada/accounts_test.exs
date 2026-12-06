defmodule Narada.AccountsTest do
  use Narada.DataCase, async: true

  alias Narada.Accounts
  alias Narada.Accounts.User

  @issuer "narada:hs256"

  defp claims(subject, extra \\ %{}), do: Map.merge(%{"sub" => subject}, extra)

  defp resolve!(subject, extra \\ %{}) do
    {:ok, user} = Accounts.resolve_claims(claims(subject, extra))
    user
  end

  test "creates a user on first sight and finds it again" do
    subject = "sub-#{System.unique_integer([:positive])}"

    user = resolve!(subject)
    assert user.issuer == @issuer
    assert user.subject == subject
    assert user.status == "active"
    assert {:ok, uuid} = Ecto.UUID.cast(user.id)
    assert uuid == user.id

    assert resolve!(subject).id == user.id
    assert Repo.aggregate(from(u in User, where: u.subject == ^subject), :count) == 1
  end

  test "the system user row exists, and a token for subject system gets a different user" do
    system = Repo.get!(User, Accounts.system_user_id())
    assert system.issuer == "narada:system"
    assert system.subject == "system"
    assert system.display_name == "System"
    assert system.status == "active"

    user = resolve!("system")
    assert user.id != system.id
    assert user.issuer == @issuer
  end

  describe "profile claims" do
    test "name and picture fill the profile" do
      user =
        resolve!("p1", %{"name" => "Ada", "picture" => "https://img.example/a.png"})

      assert user.display_name == "Ada"
      assert user.avatar_url == "https://img.example/a.png"
    end

    test "a changed claim updates the profile" do
      resolve!("p2", %{"name" => "Ada", "picture" => "https://img.example/a.png"})

      user = resolve!("p2", %{"name" => "Grace", "picture" => "http://img.example/g.png"})
      assert user.display_name == "Grace"
      assert user.avatar_url == "http://img.example/g.png"
      assert Repo.get!(User, user.id).display_name == "Grace"
    end

    test "name is trimmed and cut at 100 characters" do
      user = resolve!("p3", %{"name" => "  " <> String.duplicate("a", 150) <> "  "})
      assert user.display_name == String.duplicate("a", 100)
    end

    test "picture is ignored when over 2048 characters or not http(s)" do
      long = "https://img.example/" <> String.duplicate("a", 2040)
      assert String.length(long) > 2048

      for bad <- [long, "ftp://img.example/a.png", "javascript:alert(1)", "not a url", 42] do
        assert resolve!("p4-#{System.unique_integer([:positive])}", %{"picture" => bad}).avatar_url ==
                 nil
      end

      resolve!("p5", %{"picture" => "https://img.example/a.png"})
      assert resolve!("p5", %{"picture" => long}).avatar_url == "https://img.example/a.png"
    end

    test "an absent claim keeps the stored value" do
      resolve!("p6", %{"name" => "Ada", "picture" => "https://img.example/a.png"})

      user = resolve!("p6")
      assert user.display_name == "Ada"
      assert user.avatar_url == "https://img.example/a.png"
    end

    test "an unchanged claim does not write" do
      user = resolve!("p7", %{"name" => "Ada"})
      old = DateTime.add(user.updated_at, -3600, :second)
      Repo.update_all(from(u in User, where: u.id == ^user.id), set: [updated_at: old])

      again = resolve!("p7", %{"name" => "Ada"})
      assert again.updated_at == old
      assert Repo.get!(User, user.id).updated_at == old

      changed = resolve!("p7", %{"name" => "Ada L"})
      assert DateTime.compare(changed.updated_at, old) == :gt
    end
  end

  describe "suspension" do
    test "suspend and unsuspend set the status" do
      user = resolve!("s1")
      refute Accounts.suspended?(user.id)

      assert {:ok, %User{status: "suspended"}} = Accounts.suspend(user.id)
      assert Accounts.suspended?(user.id)
      assert {:error, :account_suspended} = Accounts.resolve_claims(claims("s1"))

      assert {:ok, %User{status: "active"}} = Accounts.unsuspend(user.id)
      refute Accounts.suspended?(user.id)
      assert {:ok, _} = Accounts.resolve_claims(claims("s1"))
    end

    test "an unknown user is not found" do
      assert {:error, :user_not_found} = Accounts.suspend(Ecto.UUID.generate())
      assert {:error, :user_not_found} = Accounts.unsuspend(Ecto.UUID.generate())
      assert {:error, :user_not_found} = Accounts.suspend("not-a-uuid")
      refute Accounts.suspended?(Ecto.UUID.generate())
    end
  end
end
