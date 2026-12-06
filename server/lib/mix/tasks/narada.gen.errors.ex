defmodule Mix.Tasks.Narada.Gen.Errors do
  @shortdoc "Writes the error catalog to docs/protocol/errors.md and errors.json"
  @moduledoc """
  Writes the error catalog (`NaradaWeb.ErrorCodes`) to `docs/protocol`: the table between
  `<!-- codes:start -->` and `<!-- codes:end -->` in `errors.md`, and `errors.json`.

  Run it from `server/` after changing the catalog. `error_catalog_test.exs` fails when either
  file differs from what the task would write.
  """
  use Mix.Task

  @start_marker "<!-- codes:start -->"
  @end_marker "<!-- codes:end -->"

  @doc "The directory of the generated files, for a run from `server/`."
  def docs_dir, do: Path.expand("../docs/protocol", File.cwd!())

  @doc "`{errors_md, errors_json}` for the current `errors_md` text."
  @spec render(String.t()) :: {String.t(), String.t()}
  def render(errors_md) do
    table = "\n" <> NaradaWeb.ErrorCodes.to_markdown_table() <> "\n"

    with [before, rest] <- String.split(errors_md, @start_marker, parts: 2),
         [_old, after_end] <- String.split(rest, @end_marker, parts: 2) do
      {before <> @start_marker <> table <> @end_marker <> after_end,
       NaradaWeb.ErrorCodes.to_json()}
    else
      _ -> Mix.raise("errors.md needs #{@start_marker} and #{@end_marker}")
    end
  end

  @impl Mix.Task
  def run(_args) do
    Mix.Task.run("app.config")
    dir = docs_dir()
    md_path = Path.join(dir, "errors.md")
    {md, json} = render(File.read!(md_path))
    File.write!(md_path, md)
    File.write!(Path.join(dir, "errors.json"), json)
    Mix.shell().info("wrote #{md_path} and errors.json")
  end
end
