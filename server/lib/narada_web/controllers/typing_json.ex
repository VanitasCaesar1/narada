defmodule NaradaWeb.TypingJSON do
  @moduledoc "The `typing` event: one member started or stopped typing in a room."

  @type t :: %{room_id: String.t(), user_id: String.t(), typing: boolean()}

  @spec event(String.t(), String.t(), boolean()) :: t()
  def event(room_id, user_id, typing) when is_boolean(typing),
    do: %{room_id: room_id, user_id: user_id, typing: typing}
end
