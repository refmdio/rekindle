defmodule Rekindle.ConfigTest do
  use ExUnit.Case, async: false

  alias Rekindle.Config

  setup do
    previous = Application.get_env(:rekindle_config_test, Rekindle)

    on_exit(fn ->
      if previous do
        Application.put_env(:rekindle_config_test, Rekindle, previous)
      else
        Application.delete_env(:rekindle_config_test, Rekindle)
      end
    end)

    :ok
  end

  test "places the client at a configured path" do
    root = tmp_dir()

    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.Egui,
      client_path: "apps/editor",
      targets: [desktop: []]
    )

    assert {:ok, project} = Config.load(:rekindle_config_test, project_root: root)
    assert project.client_path == "apps/editor"
    assert project.client_root == Path.join(root, "apps/editor")
    assert project.targets.desktop.entry == "apps/editor/src/bin/desktop.rs"
  end

  test "rejects client paths outside the project or without a package name" do
    for path <- [
          "",
          "/absolute",
          "../outside",
          "crates/./app",
          "crates//app",
          "crates/1app",
          :app
        ] do
      assert {:error, %Config.Error{kind: :invalid_client_path}} =
               Config.client_path(client_path: path)
    end
  end

  test "loads fixed project paths and configured targets" do
    root = tmp_dir()

    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.Egui,
      targets: [
        web: [
          package: "sample_ui",
          binary: "browser",
          features: ["web"],
          profiles: [dev: "fast", release: "shipping"]
        ]
      ]
    )

    assert {:ok, project} = Config.load(:rekindle_config_test, project_root: root)
    assert project.client_root == Path.join(root, "crates/app")
    assert project.public_dir == Path.join(root, "priv/static")
    assert project.plugin == Rekindle.Plugin.Egui

    assert %Config.Target{
             name: :web,
             entry: "crates/app/src/bin/web.rs",
             package: "sample_ui",
             binary: "browser",
             features: ["web"],
             profiles: %{dev: "fast", release: "shipping"}
           } = project.targets.web
  end

  test "uses the target name as the default Cargo feature" do
    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [web: [], desktop: []]
    )

    assert {:ok, project} = Config.load(:rekindle_config_test)
    assert project.targets.web.features == ["web"]
    assert project.targets.desktop.features == ["desktop"]
  end

  test "preserves an absolute public directory" do
    root = tmp_dir()
    public_dir = Path.join(root, "public")

    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [web: []],
      public_dir: public_dir
    )

    assert {:ok, project} = Config.load(:rekindle_config_test, project_root: root)
    assert project.public_dir == public_dir
  end

  test "preserves an explicitly empty Cargo feature list" do
    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [desktop: [features: []]]
    )

    assert {:ok, project} = Config.load(:rekindle_config_test)
    assert project.targets.desktop.features == []
  end

  test "loads configured auxiliary Web workers" do
    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [
        web: [
          workers: [
            storage: [
              package: "storage_worker",
              binary: "storage-worker",
              features: ["web"]
            ],
            search: []
          ]
        ]
      ]
    )

    assert {:ok, project} = Config.load(:rekindle_config_test)

    assert [
             %Config.Worker{
               name: "storage",
               package: "storage_worker",
               binary: "storage-worker",
               features: ["web"]
             },
             %Config.Worker{
               name: "search",
               package: nil,
               binary: nil,
               features: ["web"]
             }
           ] = project.targets.web.workers
  end

  test "rejects invalid worker configuration" do
    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [web: [workers: [storage: [features: "web"]]]]
    )

    assert {:error, %Config.Error{kind: :invalid_features}} =
             Config.load(:rekindle_config_test)

    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [web: [workers: [storage: [unknown: true]]]]
    )

    assert {:error, %Config.Error{kind: :unknown_key}} =
             Config.load(:rekindle_config_test)

    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [web: [workers: [{:"bad name", []}]]]
    )

    assert {:error, %Config.Error{kind: :invalid_worker_name}} =
             Config.load(:rekindle_config_test)

    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [web: [workers: [storage: [], storage: []]]]
    )

    assert {:error, %Config.Error{kind: :duplicate_key}} =
             Config.load(:rekindle_config_test)

    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [desktop: [workers: [storage: []]]]
    )

    assert {:error, %Config.Error{kind: :desktop_workers}} =
             Config.load(:rekindle_config_test)

    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [desktop: [workers: []]]
    )

    assert {:error, %Config.Error{kind: :desktop_workers}} =
             Config.load(:rekindle_config_test)
  end

  test "rejects unknown configuration values" do
    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: :other,
      targets: [web: []]
    )

    assert {:error, %Config.Error{kind: :invalid_plugin}} =
             Config.load(:rekindle_config_test)

    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [web: []],
      unknown: true
    )

    assert {:error, %Config.Error{kind: :unknown_key}} =
             Config.load(:rekindle_config_test)

    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [web: []],
      public_dir: ""
    )

    assert {:error, %Config.Error{kind: :invalid_public_dir}} =
             Config.load(:rekindle_config_test)

    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [web: []],
      public_dir: "public"
    )

    assert {:error, %Config.Error{kind: :invalid_public_dir}} =
             Config.load(:rekindle_config_test)
  end

  test "requires a plugin and at least one target" do
    assert {:error, %Config.Error{kind: :missing_configuration}} =
             Config.load(:rekindle_config_test)

    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: []
    )

    assert {:error, %Config.Error{kind: :missing_targets}} =
             Config.load(:rekindle_config_test)
  end

  test "defaults wasm_opt to false and normalizes true and custom args on web" do
    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [web: [], desktop: []]
    )

    assert {:ok, project} = Config.load(:rekindle_config_test)
    assert project.targets.web.wasm_opt == false
    assert project.targets.desktop.wasm_opt == false
    refute Config.Target.wasm_opt_enabled?(project.targets.web)
    refute Config.web_uses_wasm_opt?(project)

    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [web: [wasm_opt: true]]
    )

    assert {:ok, project} = Config.load(:rekindle_config_test)
    assert project.targets.web.wasm_opt == Config.default_wasm_opt_args()
    assert Config.Target.wasm_opt_enabled?(project.targets.web)
    assert Config.web_uses_wasm_opt?(project)

    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [web: [wasm_opt: [args: ["-Os", "--strip-debug"]]]]
    )

    assert {:ok, project} = Config.load(:rekindle_config_test)
    assert project.targets.web.wasm_opt == ["-Os", "--strip-debug"]
    assert Config.Target.wasm_opt_enabled?(project.targets.web)
    assert Config.web_uses_wasm_opt?(project)
  end

  test "inherits and overrides wasm_opt on web workers" do
    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [
        web: [
          wasm_opt: true,
          workers: [
            inherited: [],
            custom: [wasm_opt: [args: ["-Os", "--strip-debug"]]],
            disabled: [wasm_opt: false]
          ]
        ]
      ]
    )

    assert {:ok, project} = Config.load(:rekindle_config_test)
    workers = Map.new(project.targets.web.workers, &{&1.name, &1})

    assert workers["inherited"].wasm_opt == Config.default_wasm_opt_args()
    assert workers["custom"].wasm_opt == ["-Os", "--strip-debug"]
    assert workers["disabled"].wasm_opt == false
    assert Config.Target.wasm_opt_enabled?(project.targets.web)

    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [
        web: [
          wasm_opt: false,
          workers: [
            inherited: [],
            enabled: [wasm_opt: true]
          ]
        ]
      ]
    )

    assert {:ok, project} = Config.load(:rekindle_config_test)
    workers = Map.new(project.targets.web.workers, &{&1.name, &1})

    assert project.targets.web.wasm_opt == false
    assert workers["inherited"].wasm_opt == false
    assert workers["enabled"].wasm_opt == Config.default_wasm_opt_args()
    assert Config.Target.wasm_opt_enabled?(project.targets.web)
    assert Config.web_uses_wasm_opt?(project)
  end

  test "rejects wasm_opt on desktop and invalid wasm_opt values" do
    for desktop_value <- [false, true, [args: ["-Oz"]]] do
      Application.put_env(:rekindle_config_test, Rekindle,
        plugin: Rekindle.Plugin.GPUI,
        targets: [desktop: [wasm_opt: desktop_value]]
      )

      assert {:error, %Config.Error{kind: :desktop_wasm_opt}} =
               Config.load(:rekindle_config_test)
    end

    for invalid <- [
          :yes,
          "-Oz",
          [],
          [args: []],
          [args: [""]],
          [args: ["   "]],
          [args: ["\t\n"]],
          [args: [:oz]],
          [args: ["-Oz", "--"]],
          [args: ["-Oz", "-o"]],
          [args: ["-Oz", "--output"]],
          [args: ["-Oz", "-o=out.wasm"]],
          [args: ["-Oz", "--output=out.wasm"]]
        ] do
      Application.put_env(:rekindle_config_test, Rekindle,
        plugin: Rekindle.Plugin.GPUI,
        targets: [web: [wasm_opt: invalid]]
      )

      assert {:error, %Config.Error{kind: :invalid_wasm_opt}} =
               Config.load(:rekindle_config_test)
    end

    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [web: [wasm_opt: ["-Oz"]]]
    )

    assert {:error, %Config.Error{kind: :invalid_configuration}} =
             Config.load(:rekindle_config_test)

    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [web: [wasm_opt: [args: ["-Oz"], extra: true]]]
    )

    assert {:error, %Config.Error{kind: :unknown_key}} =
             Config.load(:rekindle_config_test)

    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [web: [wasm_opt: [args: ["-Oz"], args: ["-Os"]]]]
    )

    assert {:error, %Config.Error{kind: :duplicate_key}} =
             Config.load(:rekindle_config_test)

    Application.put_env(:rekindle_config_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [web: [workers: [storage: [wasm_opt: [args: ["--output=bad.wasm"]]]]]]
    )

    assert {:error, %Config.Error{kind: :invalid_wasm_opt}} =
             Config.load(:rekindle_config_test)
  end

  defp tmp_dir do
    path =
      Path.join(
        System.tmp_dir!(),
        "rekindle-config-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(path)
    on_exit(fn -> File.rm_rf!(path) end)
    path
  end
end
