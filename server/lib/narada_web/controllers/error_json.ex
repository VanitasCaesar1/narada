defmodule NaradaWeb.ErrorJSON do
  @moduledoc """
  This module is invoked by your endpoint in case of errors on JSON requests.

  See config/config.exs.
  """

  # If you want to customize a particular status code,
  # you may add your own clauses, such as:
  #
  # def render("500.json", _assigns) do
  #   %{errors: %{detail: "Internal Server Error"}}
  # end

  # By default, Phoenix returns the status message from
  # the template name. For example, "404.json" becomes
  # "Not Found".
  @doc """
  The `/admin/v1` error envelope for a catalog code (see `NaradaWeb.ErrorCodes`):
  `{"error": {"code": "<code>", "message": "<English>", "details": {...}}}`.
  """
  def envelope(code, details \\ %{}) when is_atom(code) and is_map(details) do
    %{
      error: %{
        code: Atom.to_string(code),
        message: NaradaWeb.ErrorCodes.message(code),
        details: details
      }
    }
  end

  def render(template, _assigns) do
    %{errors: %{detail: Phoenix.Controller.status_message_from_template(template)}}
  end
end
