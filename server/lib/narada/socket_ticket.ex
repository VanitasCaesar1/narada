defmodule Narada.SocketTicket do
  @moduledoc "Short-lived browser credential for opening an authenticated socket."

  @salt "browser socket ticket"
  @max_age 60

  def issue(user_id, device_id) when is_binary(user_id) and is_binary(device_id) do
    signed_at = System.system_time(:second)
    claims = %{"user_id" => user_id, "device_id" => device_id}

    ticket =
      Phoenix.Token.sign(NaradaWeb.Endpoint, @salt, claims,
        signed_at: signed_at,
        max_age: @max_age
      )

    {ticket, DateTime.from_unix!(signed_at + @max_age)}
  end

  def verify(ticket) when is_binary(ticket) do
    with {:ok, %{"user_id" => user_id, "device_id" => device_id} = claims}
         when is_binary(user_id) and user_id != "" and is_binary(device_id) and device_id != "" <-
           Phoenix.Token.verify(NaradaWeb.Endpoint, @salt, ticket, max_age: @max_age) do
      {:ok, claims}
    else
      _ -> {:error, :invalid}
    end
  end

  def verify(_ticket), do: {:error, :invalid}
end
