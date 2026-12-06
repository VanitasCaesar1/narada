defmodule NaradaWeb.Admin.TokenController do
  use NaradaWeb, :controller

  alias Narada.{Accounts, Auth}

  action_fallback NaradaWeb.FallbackController

  @types %{subject: :string, ttl_seconds: :integer, name: :string, picture: :string}

  def create(conn, params) do
    with :ok <- check_enabled(),
         {:ok, attrs} <- validate(params),
         {:ok, user} <- Accounts.ensure_user(attrs.subject),
         {:ok, token, expires_at} <- Auth.mint_token(attrs) do
      conn
      |> put_status(:created)
      |> json(%{
        data: %{
          token: token,
          token_type: "Bearer",
          expires_at: Narada.Timestamp.encode(expires_at),
          user_id: user.id,
          subject: user.subject
        }
      })
    end
  end

  defp check_enabled do
    enabled = :narada |> Application.get_env(:admin, []) |> Keyword.get(:token_mint, false)
    if enabled and Auth.mode() == :hs256, do: :ok, else: {:error, :token_mint_disabled}
  end

  defp validate(params) do
    changeset =
      {%{ttl_seconds: 3600}, @types}
      |> Ecto.Changeset.cast(params, Map.keys(@types))
      |> Ecto.Changeset.validate_required([:subject, :ttl_seconds])
      |> Ecto.Changeset.validate_change(:subject, fn :subject, subject ->
        if byte_size(subject) in 1..255,
          do: [],
          else: [subject: "must be 1 to 255 bytes"]
      end)
      |> Ecto.Changeset.validate_number(:ttl_seconds,
        greater_than_or_equal_to: 60,
        less_than_or_equal_to: 86_400
      )
      |> Ecto.Changeset.validate_length(:name, max: 100)
      |> Ecto.Changeset.validate_length(:picture, max: 2048)

    case Ecto.Changeset.apply_action(changeset, :insert) do
      {:ok, attrs} -> {:ok, attrs}
      {:error, changeset} -> {:error, changeset}
    end
  end
end
