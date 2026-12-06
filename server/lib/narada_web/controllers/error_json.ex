defmodule NaradaWeb.ErrorJSON do
  @moduledoc """
  The error object, for HTTP and for channel replies:

      {"code": "room_frozen", "message": "The room is read-only.", "status": 403, "details": {}}

  HTTP bodies wrap it as `{"error": <object>}`; channel replies and join errors are the object
  itself. `code`, `message` and `status` come from `NaradaWeb.ErrorCodes`. Phoenix renders
  its own errors (unknown route, unparsable body, exceptions) through `render/2`.
  """

  import Plug.Conn, only: [put_resp_header: 3, put_status: 2]

  alias NaradaWeb.ErrorCodes

  @doc "The error object of a catalog code with `details`."
  @spec error(atom(), map()) :: map()
  def error(code, details \\ %{}) when is_atom(code) and is_map(details) do
    %{
      code: Atom.to_string(code),
      message: ErrorCodes.message(code),
      status: ErrorCodes.status(code),
      details: details
    }
  end

  @doc "The error object for a domain reason, through `NaradaWeb.ErrorCodes.from_reason/1`."
  @spec from_reason(term()) :: map()
  def from_reason(reason) do
    {code, details} = ErrorCodes.from_reason(reason)
    error(code, details)
  end

  @doc """
  Sends the error of `code` as the HTTP response. A `details.retry_after` also sets the
  `Retry-After` header, and so does any 503 code (`Retry-After: 5`). It does not halt the
  connection.
  """
  @spec respond(Plug.Conn.t(), atom(), map()) :: Plug.Conn.t()
  def respond(conn, code, details \\ %{}) do
    status = ErrorCodes.status(code)

    conn =
      case details do
        %{retry_after: seconds} ->
          put_resp_header(conn, "retry-after", Integer.to_string(seconds))

        _ when status == 503 ->
          put_resp_header(conn, "retry-after", "5")

        _ ->
          conn
      end

    conn
    |> put_status(status)
    |> Phoenix.Controller.json(%{error: error(code, details)})
  end

  @doc """
  Renders an error Phoenix raised, from its template name such as `"404.json"`: 404 is
  `not_found`, 406 `not_acceptable`, 413 `payload_too_large`, 415 `unsupported_media_type`, any other 4xx `invalid_request`
  and anything else `internal`. The body's `status` is the status of the response.
  """
  def render(template, _assigns) do
    status = template_status(template)

    code =
      case status do
        404 -> :not_found
        406 -> :not_acceptable
        413 -> :payload_too_large
        415 -> :unsupported_media_type
        status when status in 400..499 -> :invalid_request
        _ -> :internal
      end

    %{error: %{error(code) | status: status}}
  end

  defp template_status(template) do
    case template |> String.split(".") |> hd() |> Integer.parse() do
      {status, ""} when status in 100..599 -> status
      _ -> 500
    end
  end
end
