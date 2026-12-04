defmodule Mix.Tasks.Rekindle.AssetsTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  setup do
    previous = Application.get_env(:rekindle, Rekindle)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:rekindle, Rekindle, previous),
        else: Application.delete_env(:rekindle, Rekindle)
    end)

    root = Path.join(System.tmp_dir!(), "rekindle-assets-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  test "copies binary assets byte for byte and keeps existing files", %{root: root} do
    Application.put_env(:rekindle, Rekindle, plugin: Rekindle.Plugin.GPUI, targets: [web: []])

    [{destination, source}] =
      Rekindle.Plugin.GPUI |> Rekindle.Install.Client.assets("crates/app") |> Enum.to_list()

    File.cd!(root, fn ->
      Mix.Task.reenable("rekindle.assets")
      assert capture_io(fn -> Mix.Tasks.Rekindle.Assets.run([]) end) =~ "Created #{destination}"
      assert File.read!(destination) == File.read!(source)

      File.write!(destination, "application-owned")
      Mix.Task.reenable("rekindle.assets")
      assert capture_io(fn -> Mix.Tasks.Rekindle.Assets.run([]) end) =~ "keeping it"
      assert File.read!(destination) == "application-owned"
    end)
  end
end
