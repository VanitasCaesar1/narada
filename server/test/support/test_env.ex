defmodule Narada.TestEnv do
  @moduledoc """
  Changes an application setting for one test and restores it afterwards. A module that
  calls it must not be `async`.
  """

  @doc "Puts `value` under `key` of the `:narada` app and restores the old value on exit."
  def put(key, value) do
    previous = Application.fetch_env(:narada, key)

    ExUnit.Callbacks.on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:narada, key, old)
        :error -> Application.delete_env(:narada, key)
      end
    end)

    Application.put_env(:narada, key, value)
  end
end
