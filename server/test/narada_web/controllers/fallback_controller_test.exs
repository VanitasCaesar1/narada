defmodule NaradaWeb.FallbackControllerTest do
  use NaradaWeb.ConnCase, async: true

  alias NaradaWeb.ErrorCodes
  alias NaradaWeb.FallbackController

  @catalog [
    unauthorized: 401,
    token_mint_disabled: 403,
    room_not_found: 404,
    user_not_found: 404,
    kind_mismatch: 409,
    direct_members_fixed: 409,
    member_limit: 409,
    last_admin: 409,
    operation_conflict: 409,
    user_suspended: 409,
    validation_failed: 422,
    sender_required: 422,
    sender_not_member: 422,
    internal: 500
  ]

  defp call(conn, result) do
    conn |> Phoenix.Controller.accepts(["json"]) |> FallbackController.call(result)
  end

  test "ErrorCodes holds exactly the admin catalog" do
    assert Enum.sort(ErrorCodes.codes()) == Enum.sort(Keyword.keys(@catalog))
  end

  test "every catalog code maps to its status and envelope", %{conn: conn} do
    for {code, status} <- @catalog do
      assert ErrorCodes.status(code) == status
      conn = call(conn, {:error, code})
      assert conn.status == status

      assert %{"error" => %{"code" => name, "message" => message, "details" => %{}}} =
               json_response(conn, status)

      assert name == Atom.to_string(code)
      assert message == ErrorCodes.message(code)
      assert is_binary(message) and message != ""
    end
  end

  test "an unknown reason is internal", %{conn: conn} do
    assert %{"error" => %{"code" => "internal"}} =
             conn |> call({:error, :something_else}) |> json_response(500)

    assert %{"error" => %{"code" => "internal"}} =
             conn |> call({:error, {:weird, 1}}) |> json_response(500)
  end

  test "a changeset gives validation_failed with fields as field to a list of messages",
       %{conn: conn} do
    types = %{name: :string, age: :integer}

    changeset =
      {%{}, types}
      |> Ecto.Changeset.cast(%{"age" => "x"}, Map.keys(types))
      |> Ecto.Changeset.validate_required([:name])
      |> Ecto.Changeset.validate_length(:name, min: 3)

    body = conn |> call({:error, changeset}) |> json_response(422)

    assert body["error"]["code"] == "validation_failed"

    assert body["error"]["details"]["fields"] == %{
             "name" => ["can't be blank"],
             "age" => ["is invalid"]
           }

    short =
      {%{}, types}
      |> Ecto.Changeset.cast(%{"name" => "ab"}, [:name])
      |> Ecto.Changeset.validate_length(:name, min: 3)

    assert %{
             "error" => %{
               "details" => %{"fields" => %{"name" => ["should be at least 3 character(s)"]}}
             }
           } =
             conn |> call({:error, short}) |> json_response(422)
  end
end
