defmodule Narada.Chat.ReactionPolicy do
  @moduledoc """
  What counts as a reaction: one short emoji sequence (flags, skin tones and ZWJ families are
  several code points but one grapheme or two), never free text. The column is varchar(255);
  anything longer is rejected before insert.
  """

  @max_graphemes 2
  @max_bytes 64

  @spec validate(term()) :: :ok | {:error, :invalid_reaction}
  def validate(emoji) when is_binary(emoji) do
    # Invalid UTF-8 is refused first: `String.trim/1` and `String.length/1` can raise on it.
    cond do
      not String.valid?(emoji) -> {:error, :invalid_reaction}
      emoji == "" or String.trim(emoji) != emoji -> {:error, :invalid_reaction}
      byte_size(emoji) > @max_bytes -> {:error, :invalid_reaction}
      String.length(emoji) > @max_graphemes -> {:error, :invalid_reaction}
      String.match?(emoji, ~r/[\p{L}\p{N}\p{P}\s]/u) -> {:error, :invalid_reaction}
      true -> :ok
    end
  end

  def validate(_emoji), do: {:error, :invalid_reaction}
end
