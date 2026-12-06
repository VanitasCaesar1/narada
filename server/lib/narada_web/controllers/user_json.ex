defmodule NaradaWeb.UserJSON do
  @moduledoc "The `user` shape, for `GET /api/v1/users`."

  alias Narada.Accounts.User

  @type t :: %{
          user_id: String.t(),
          subject: String.t(),
          display_name: String.t() | nil,
          avatar_url: String.t() | nil
        }

  @spec user(%User{}) :: t()
  def user(%User{} = user) do
    %{
      user_id: user.id,
      subject: user.subject,
      display_name: user.display_name,
      avatar_url: user.avatar_url
    }
  end

  # `render/3` entry point.
  def index(%{users: users}), do: %{data: Enum.map(users, &user/1)}
end
