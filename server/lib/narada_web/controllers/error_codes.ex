defmodule NaradaWeb.ErrorCodes do
  @moduledoc """
  The `/admin/v1` error catalog: each code with its HTTP status and English message. It holds
  only the codes the admin controllers emit. Client routes keep their integer error shape.
  """

  @catalog %{
    unauthorized: {401, "Missing, wrong or unknown admin key."},
    token_mint_disabled: {403, "Token minting is disabled."},
    room_not_found: {404, "Room not found."},
    user_not_found: {404, "User not found."},
    kind_mismatch: {409, "The room exists with another kind."},
    direct_members_fixed: {409, "The members of a direct room cannot be changed."},
    member_limit: {409, "A room holds at most 100 members."},
    last_admin: {409, "A room needs at least one admin."},
    operation_conflict: {409, "The same operation id was used for a different request."},
    user_suspended: {409, "The user is suspended."},
    validation_failed: {422, "The request is invalid."},
    sender_required: {422, "A sender_subject is required for this message type."},
    sender_not_member: {422, "The sender is not an active member of the room."},
    internal: {500, "Internal error."}
  }

  @doc "Every code in the catalog."
  @spec codes() :: [atom()]
  def codes, do: Map.keys(@catalog)

  @doc "`true` when `code` is in the catalog."
  @spec known?(term()) :: boolean()
  def known?(code), do: is_atom(code) and is_map_key(@catalog, code)

  @doc "The HTTP status of a catalog code."
  @spec status(atom()) :: pos_integer()
  def status(code), do: @catalog |> Map.fetch!(code) |> elem(0)

  @doc "The English message of a catalog code."
  @spec message(atom()) :: String.t()
  def message(code), do: @catalog |> Map.fetch!(code) |> elem(1)
end
