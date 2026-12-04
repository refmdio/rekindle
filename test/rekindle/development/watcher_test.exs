defmodule Rekindle.Development.WatcherTest do
  use ExUnit.Case, async: true

  alias Rekindle.Development.Watcher

  @root "/project/crates/app"
  @target "/project/target"

  test "rebuilds only the affected target for client entry points and public files" do
    assert Watcher.targets(@root, "/project/crates/app/src/bin/web.rs", @target) == [:web]
    assert Watcher.targets(@root, "/project/crates/app/src/bin/desktop.rs", @target) == [:desktop]
    assert Watcher.targets(@root, "/project/crates/app/public/icon.svg", @target) == [:web]
    assert Watcher.targets(@root, "/project/crates/app/src/lib.rs", @target) == [:web, :desktop]
  end

  test "rebuilds both targets for other workspace crates" do
    assert Watcher.targets(@root, "/project/crates/protocol/src/lib.rs", @target) ==
             [:web, :desktop]
  end

  test "ignores build output and Git metadata" do
    assert Watcher.targets(@root, "/project/target/debug/app", @target) == []
    assert Watcher.targets(@root, "/project/crates/protocol/.git/index", @target) == []
  end
end

defmodule Rekindle.Development.WatcherRefreshTest do
  use ExUnit.Case, async: false

  alias Rekindle.Development.Watcher

  @moduletag timeout: 120_000

  setup do
    root = Path.join(System.tmp_dir!(), "rekindle-watcher-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(root) end)

    write_package(root, "crates/app")
    File.write!(Path.join(root, "Cargo.toml"), workspace(["crates/app"]))

    project = %Rekindle.Config{
      otp_app: :rekindle_watcher_test,
      root: root,
      client_path: "crates/app",
      client_root: Path.join(root, "crates/app"),
      plugin: Rekindle.Plugin.GPUI,
      targets: %{},
      public_dir: Path.join(root, "priv/static")
    }

    %{root: root, project: project}
  end

  test "watches crates added to the workspace without restarting", %{root: root, project: project} do
    watcher =
      start_supervised!(
        {Watcher,
         builder: self(),
         root: project.client_root,
         project: project,
         directories: [project.client_root],
         target_directory: Path.join(root, "target"),
         poll_interval: 50}
      )

    assert_receive {:"$gen_cast", {:rebuild, :all}}, 5_000

    write_package(root, "crates/protocol")
    File.write!(Path.join(root, "Cargo.toml"), workspace(["crates/app", "crates/protocol"]))

    assert_receive {:"$gen_cast", {:rebuild, :all}}, 30_000

    assert eventually(fn ->
             Path.join(root, "crates/protocol") in :sys.get_state(watcher).directories
           end)

    # The new file watcher needs a moment to establish its watches.
    assert edit_until_rebuild(Path.join(root, "crates/protocol/src/lib.rs"), 50)
  end

  defp edit_until_rebuild(_path, 0), do: false

  defp edit_until_rebuild(path, attempts) do
    File.write!(path, "pub fn changed() -> u32 { #{attempts} }\n")

    receive do
      {:"$gen_cast", {:rebuild, [:web, :desktop]}} -> true
    after
      200 -> edit_until_rebuild(path, attempts - 1)
    end
  end

  defp write_package(root, path) do
    name = Path.basename(path)
    File.mkdir_p!(Path.join([root, path, "src"]))

    File.write!(Path.join([root, path, "Cargo.toml"]), """
    [package]
    name = "#{name}"
    version = "0.1.0"
    edition = "2024"
    """)

    File.write!(Path.join([root, path, "src/lib.rs"]), "")
  end

  defp workspace(members) do
    """
    [workspace]
    resolver = "3"
    members = #{inspect(members)}
    """
  end

  defp eventually(check, attempts \\ 100) do
    cond do
      check.() -> true
      attempts == 0 -> false
      true -> Process.sleep(50) && eventually(check, attempts - 1)
    end
  end
end
