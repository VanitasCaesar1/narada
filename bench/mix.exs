defmodule Bench.MixProject do
  use Mix.Project

  def project do
    [
      app: :bench,
      version: "0.1.0",
      elixir: "~> 1.17",
      start_permanent: false,
      deps: deps()
    ]
  end

  def application do
    [
      mod: {Bench.Application, []},
      extra_applications: [:logger, :os_mon, :crypto, :ssl]
    ]
  end

  defp deps do
    [
      {:mint_web_socket, "~> 1.0"},
      {:req, "~> 0.7"},
      {:jason, "~> 1.4"}
    ]
  end
end
