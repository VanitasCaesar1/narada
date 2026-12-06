defmodule Narada.TestToken do
  @moduledoc false
  @doc "Signs a token for the fixture user `user_id`, with the user's subject as `sub`."
  def sign(user_id, extra \\ %{}) do
    Narada.Fixtures.ensure_user!(user_id)
    config = Application.get_env(:narada, Narada.Auth)
    hs256 = Keyword.fetch!(config, :hs256)

    claims =
      Map.merge(
        %{
          "sub" => Narada.Fixtures.subject_for(user_id),
          "iss" => hs256[:issuer],
          "aud" => [List.first(config[:audiences])],
          "exp" => Joken.current_time() + 3_600
        },
        extra
      )

    signer = Joken.Signer.create("HS256", hs256[:secret])
    {:ok, token, _} = Joken.encode_and_sign(claims, signer)
    token
  end
end
