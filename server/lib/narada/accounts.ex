defmodule Narada.Accounts do
  @moduledoc """
  Users and account status.

  A user is identified by the token `issuer` and `sub`. Every authenticated
  request resolves its token claims to a `users` row, creating the row on first
  sight (just-in-time creation, no cache). Every user-id column elsewhere in the
  schema holds `users.id`.
  """

  import Ecto.Query

  alias Narada.{Auth, Devices, Repo}
  alias Narada.Accounts.User
  alias NaradaWeb.Params

  @system_user_id "00000000-0000-0000-0000-000000000001"
  @max_name_length 100
  @max_picture_length 2048

  @doc "The id of the reserved system user (`narada:system`)."
  def system_user_id, do: @system_user_id

  @doc "Returns a user by id, or nil."
  def get_user(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> Repo.get(User, uuid)
      :error -> nil
    end
  end

  @doc """
  Finds the user of a subject under the deployment's issuer, creating the row
  when there is none. The subject must be 1 to 255 bytes without a NUL character.
  """
  def ensure_user(subject) do
    if storable_subject?(subject) do
      issuer = Auth.user_issuer()

      case Repo.get_by(User, issuer: issuer, subject: subject) do
        nil -> {:ok, insert_user(issuer, subject, nil, nil)}
        user -> {:ok, user}
      end
    else
      subject_error()
    end
  end

  # 1 to 255 bytes and no NUL, which PostgreSQL cannot store in a `text` column.
  defp storable_subject?(subject),
    do: is_binary(subject) and byte_size(subject) in 1..255 and Params.nul_free?(subject)

  defp subject_error do
    {:error,
     {%{}, %{subject: :string}}
     |> Ecto.Changeset.change()
     |> Ecto.Changeset.add_error(:subject, "must be 1 to 255 bytes without a NUL character")}
  end

  @doc "The users of `subjects` under the deployment's issuer, as a map from subject to user."
  def users_by_subjects(subjects) when is_list(subjects) do
    issuer = Auth.user_issuer()

    from(u in User, where: u.issuer == ^issuer and u.subject in ^subjects)
    |> Repo.all()
    |> Map.new(&{&1.subject, &1})
  end

  @doc "The users with the given ids, as a map from id to user."
  def users_by_ids(ids) when is_list(ids) do
    from(u in User, where: u.id in ^ids) |> Repo.all() |> Map.new(&{&1.id, &1})
  end

  @doc """
  Validates a profile field that an admin supplies. `nil` is valid (it clears the field).
  Returns `{:ok, value}` (a name is trimmed) or `{:error, message}`.
  """
  def validate_profile_field(_field, nil), do: {:ok, nil}

  def validate_profile_field(:display_name, name) when is_binary(name) do
    trimmed = String.trim(name)

    if String.length(trimmed) in 1..@max_name_length,
      do: {:ok, trimmed},
      else: {:error, "must be 1 to #{@max_name_length} characters"}
  end

  def validate_profile_field(:display_name, _), do: {:error, "must be a string"}

  def validate_profile_field(:avatar_url, url) when is_binary(url) do
    case normalize_picture(url) do
      nil -> {:error, "must be an http or https URL of at most #{@max_picture_length} characters"}
      url -> {:ok, url}
    end
  end

  def validate_profile_field(:avatar_url, _), do: {:error, "must be a string"}

  @doc "Finds the user of a subject under the deployment's issuer, without creating one."
  def find_by_subject(subject) when is_binary(subject) do
    with true <- Params.nul_free?(subject),
         %User{} = user <- Repo.get_by(User, issuer: Auth.user_issuer(), subject: subject) do
      {:ok, user}
    else
      _ -> {:error, :user_not_found}
    end
  end

  @doc """
  Resolves verified token claims to a user, creating the row when it is missing.

  `name` and `picture` update the stored profile only when they are valid and
  differ from what is stored. Returns `{:error, :account_suspended}` for a
  suspended user.
  """
  def resolve_claims(%{"sub" => subject} = claims) when is_binary(subject) do
    issuer = Auth.user_issuer()
    name = normalize_name(claims["name"])
    picture = normalize_picture(claims["picture"])

    user =
      case Repo.get_by(User, issuer: issuer, subject: subject) do
        nil -> insert_user(issuer, subject, name, picture)
        user -> user
      end

    user = update_profile(user, name, picture)

    if user.status == "suspended", do: {:error, :account_suspended}, else: {:ok, user}
  end

  @doc "True when the user exists and is suspended."
  def suspended?(user_id) do
    case Ecto.UUID.cast(user_id) do
      {:ok, uuid} ->
        Repo.exists?(from u in User, where: u.id == ^uuid and u.status == "suspended")

      :error ->
        false
    end
  end

  @doc """
  Suspends a user and disconnects their live sockets with the reason
  `account_suspended`.
  """
  def suspend(user_id) do
    with {:ok, user} <- set_status(user_id, "suspended") do
      Devices.disconnect_user(user.id, "account_suspended")
      {:ok, user}
    end
  end

  @doc "Lifts a suspension."
  def unsuspend(user_id), do: set_status(user_id, "active")

  defp set_status(user_id, status) do
    case get_user(user_id) do
      nil ->
        {:error, :user_not_found}

      user ->
        user |> Ecto.Changeset.change(status: status) |> Repo.update()
    end
  end

  defp insert_user(issuer, subject, name, picture) do
    # Two first requests can race: the loser's insert does nothing and the row
    # is read again.
    Repo.insert(
      %User{issuer: issuer, subject: subject, display_name: name, avatar_url: picture},
      on_conflict: :nothing,
      conflict_target: [:issuer, :subject]
    )

    Repo.get_by!(User, issuer: issuer, subject: subject)
  end

  defp update_profile(user, name, picture) do
    changes =
      [display_name: name, avatar_url: picture]
      |> Enum.reject(fn {field, value} -> is_nil(value) or Map.get(user, field) == value end)

    if changes == [] do
      user
    else
      user |> Ecto.Changeset.change(changes) |> Repo.update!()
    end
  end

  defp normalize_name(name) when is_binary(name) do
    case name |> String.trim() |> String.slice(0, @max_name_length) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_name(_), do: nil

  defp normalize_picture(picture)
       when is_binary(picture) and byte_size(picture) <= @max_picture_length do
    case URI.parse(picture) do
      %URI{scheme: scheme, host: host}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        picture

      _ ->
        nil
    end
  end

  defp normalize_picture(_), do: nil
end
