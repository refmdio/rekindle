defmodule Rekindle.DocsTest do
  use ExUnit.Case, async: true

  @readme Path.expand("../../README.md", __DIR__)

  test "one-shot igniter.new command stays non-interactive" do
    block =
      @readme
      |> File.read!()
      |> extract_console_block("mix igniter.new")

    assert block =~ "--with phx.new"
    assert block =~ "--install rekindle"
    assert block =~ "--plugin gpui"
    assert block =~ "--targets web,desktop"

    assert block =~ "--yes",
           "igniter.new pauses on the package version prompt without --yes and leaves Rekindle uninstalled"
  end

  defp extract_console_block(source, marker) do
    source
    |> String.split("\`\`\`console")
    |> Enum.map(fn block ->
      block
      |> String.split("\`\`\`", parts: 2)
      |> hd()
    end)
    |> Enum.find(&String.contains?(&1, marker))
  end
end
