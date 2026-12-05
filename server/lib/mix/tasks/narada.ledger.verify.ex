defmodule Mix.Tasks.Narada.Ledger.Verify do
  use Mix.Task

  @shortdoc "Verifies the ordered room ledger invariants"

  @impl Mix.Task
  def run(_args) do
    Mix.Task.run("app.start")

    case Narada.Ledger.Verify.verify() do
      :ok -> Mix.shell().info("ledger invariants verified")
      {:error, failures} -> Mix.raise("ledger invariant failures: #{inspect(failures)}")
    end
  end
end
