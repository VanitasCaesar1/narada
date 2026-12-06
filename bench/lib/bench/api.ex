defmodule Bench.Api do
  @moduledoc """
  The HTTP side of the harness: a thin layer over Req that returns `{:ok, status, body}` or
  `{:error, code}`.

  `code` is the server's error code (`{"error": {"code": ...}}`), `http_<status>` for another
  error response, or `transport_<reason>` when no response arrived.
  """

  @type t :: Req.Request.t()
  @type result :: {:ok, pos_integer(), term()} | {:error, String.t()}

  @doc "A client for the server at `url`, with the bearer `token` when given."
  @spec new(String.t(), String.t() | nil) :: t()
  def new(url, token \\ nil) do
    base =
      Req.new(
        base_url: url,
        finch: [name: Bench.Finch],
        retry: false,
        receive_timeout: 30_000,
        decode_body: :json
      )

    if token, do: Req.Request.put_header(base, "authorization", "Bearer " <> token), else: base
  end

  @doc "Sends a request; `method` is `:get`, `:post` or `:put`, `body` a map or `nil`."
  @spec request(t(), atom(), String.t(), map() | nil) :: result()
  def request(req, method, path, body \\ nil) do
    opts = [method: method, url: path] ++ if(body, do: [json: body], else: [])

    case Req.request(req, opts) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        {:ok, status, body}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:error, error_code(status, body)}

      {:error, exception} ->
        {:error, "transport_" <> transport_reason(exception)}
    end
  end

  @doc "The error code of an error response."
  @spec error_code(pos_integer(), term()) :: String.t()
  def error_code(_status, %{"error" => %{"code" => code}}) when is_binary(code) and code != "",
    do: code

  def error_code(status, _body), do: "http_#{status}"

  defp transport_reason(%{reason: reason}) when is_atom(reason), do: Atom.to_string(reason)

  defp transport_reason(%{__exception__: true} = exception),
    do: exception |> Map.get(:reason) |> inspect_reason()

  defp transport_reason(other), do: inspect_reason(other)

  defp inspect_reason(reason),
    do: reason |> inspect() |> String.replace(~r/[^a-z0-9_]+/i, "_") |> String.trim("_")
end
