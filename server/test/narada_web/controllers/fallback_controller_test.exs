defmodule NaradaWeb.FallbackControllerTest do
  use NaradaWeb.ConnCase, async: true

  @moduletag :capture_log

  alias NaradaWeb.ErrorCodes
  alias NaradaWeb.FallbackController

  @admin_catalog [
    unauthorized: 401,
    token_mint_disabled: 403,
    room_not_found: 404,
    user_not_found: 404,
    kind_mismatch: 409,
    direct_members_fixed: 409,
    last_admin: 409,
    user_suspended: 409,
    validation_failed: 422,
    operation_conflict: 422,
    sender_required: 422,
    sender_not_member: 422
  ]

  defp call(conn, result, path \\ "/admin/v1/x") do
    %{conn | path_info: String.split(path, "/", trim: true)}
    |> Phoenix.Controller.accepts(["json"])
    |> FallbackController.call(result)
  end

  test "every admin reason maps to its status and the error object", %{conn: conn} do
    for {code, status} <- @admin_catalog, code not in [:unauthorized, :validation_failed] do
      conn = call(conn, {:error, code})
      assert conn.status == status
      assert ErrorCodes.status(code) == status

      assert %{
               "error" => %{
                 "code" => name,
                 "message" => message,
                 "status" => ^status,
                 "details" => %{}
               }
             } = json_response(conn, status)

      assert name == Atom.to_string(code)
      assert message == ErrorCodes.message(code)
    end
  end

  test "admin-only reasons are internal on a client route", %{conn: conn} do
    assert %{"error" => %{"code" => "internal", "status" => 500}} =
             conn |> call({:error, :kind_mismatch}, "/api/v1/x") |> json_response(500)
  end

  test "an unknown reason is internal", %{conn: conn} do
    assert %{"error" => %{"code" => "internal"}} =
             conn |> call({:error, :something_else}) |> json_response(500)

    assert %{"error" => %{"code" => "internal"}} =
             conn |> call({:error, {:weird, 1}}) |> json_response(500)

    assert %{"error" => %{"code" => "internal"}} = conn |> call(:nonsense) |> json_response(500)
  end

  test "a changeset gives validation_failed with fields as a list of field, code, message, limit",
       %{conn: conn} do
    types = %{name: :string, age: :integer}

    changeset =
      {%{}, types}
      |> Ecto.Changeset.cast(%{"age" => "x"}, Map.keys(types))
      |> Ecto.Changeset.validate_required([:name])
      |> Ecto.Changeset.validate_length(:name, min: 3)

    body = conn |> call({:error, changeset}) |> json_response(422)

    assert body["error"]["code"] == "validation_failed"

    assert body["error"]["details"]["fields"] == [
             %{"field" => "age", "code" => "invalid", "message" => "is invalid", "limit" => nil},
             %{
               "field" => "name",
               "code" => "required",
               "message" => "can't be blank",
               "limit" => nil
             }
           ]

    short =
      {%{}, types}
      |> Ecto.Changeset.cast(%{"name" => "ab"}, [:name])
      |> Ecto.Changeset.validate_length(:name, min: 3)

    assert %{
             "error" => %{
               "details" => %{
                 "fields" => [
                   %{
                     "field" => "name",
                     "code" => "too_short",
                     "message" => "should be at least 3 character(s)",
                     "limit" => 3
                   }
                 ]
               }
             }
           } = conn |> call({:error, short}) |> json_response(422)
  end

  test "field codes follow the validation metadata" do
    types = %{a: :string, b: :string, c: :string, d: :string}

    changeset =
      {%{}, types}
      |> Ecto.Changeset.cast(%{"a" => "toolong", "b" => "x", "c" => "zz", "d" => "q"}, [
        :a,
        :b,
        :c,
        :d
      ])
      |> Ecto.Changeset.validate_length(:a, max: 3)
      |> Ecto.Changeset.validate_format(:b, ~r/^\d+$/)
      |> Ecto.Changeset.validate_inclusion(:c, ["a"])
      |> Ecto.Changeset.validate_exclusion(:d, ["q"])

    assert ErrorCodes.changeset_fields(changeset) |> Map.new(&{&1.field, {&1.code, &1.limit}}) ==
             %{
               "a" => {"too_long", 3},
               "b" => {"invalid_format", nil},
               "c" => {"not_allowed", nil},
               "d" => {"not_allowed", nil}
             }
  end
end
