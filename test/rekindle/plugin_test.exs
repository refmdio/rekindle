defmodule Rekindle.PluginTest do
  use ExUnit.Case, async: false

  alias Rekindle.Install.Client
  alias Rekindle.Plugin
  alias Rekindle.Plugin.Cargo
  alias Rekindle.Plugin.Cargo.Dependency

  @moduletag timeout: 600_000
  @plugins [
    gpui: Rekindle.Plugin.GPUI,
    egui: Rekindle.Plugin.Egui,
    slint: Rekindle.Plugin.Slint,
    iced: Rekindle.Plugin.Iced
  ]

  defmodule CustomPlugin do
    @behaviour Rekindle.Plugin

    @impl true
    def name, do: "custom"

    @impl true
    def spec(options) do
      base = Rekindle.Plugin.GPUI.spec([])
      %{base | name: name(), web: %{base.web | host: Keyword.get(options, :host, "")}}
    end
  end

  test "loads an external plugin module with options" do
    plugin = {CustomPlugin, host: ~s(<canvas id="custom"></canvas>)}

    assert {:ok, {CustomPlugin, [host: _host], spec}} = Plugin.load(plugin)
    assert spec.name == "custom"
    assert spec.web.host == ~s(<canvas id="custom"></canvas>)
    assert client_files(render!(plugin, [:desktop]))["src/bin/desktop.rs"] =~ "app::open"
  end

  test "rejects incomplete Cargo dependencies" do
    refute Cargo.valid?(%Cargo{dependencies: [%Dependency{name: nil, version: "1"}]})
    refute Cargo.valid?(%Cargo{dependencies: [%Dependency{name: "example"}]})
    refute Cargo.valid?(%Cargo{dependencies: [%Dependency{name: "example", git: "git"}]})

    refute Cargo.valid?(%Cargo{
             dependencies: [%Dependency{name: "example", version: "1", features: [""]}]
           })
  end

  test "renders application-owned sources for every built-in plugin" do
    assert Enum.sort(Plugin.builtin_names()) == [:egui, :gpui, :iced, :slint]

    for {name, module} <- @plugins do
      spec = Plugin.spec(module)
      rendered = render!(module, [:web, :desktop])
      both = client_files(rendered)
      root = root_files(rendered)
      web = client_files(render!(module, [:web]))
      desktop = client_files(render!(module, [:desktop]))

      expected_files =
        case name do
          :gpui -> ["Cargo.toml", "assets/fonts/OFL.txt", "src/lib.rs"]
          :egui -> ["Cargo.toml", "src/app.rs", "src/lib.rs"]
          :slint -> ["Cargo.toml", "build.rs", "src/lib.rs", "ui/app-window.slint"]
          :iced -> ["Cargo.toml", "src/lib.rs"]
        end

      assert Map.keys(both) |> Enum.sort() ==
               Enum.sort(expected_files ++ ["src/bin/desktop.rs", "src/bin/web.rs"])

      assert Map.keys(root) |> Enum.sort() == ["Cargo.lock", "Cargo.toml", "rust-toolchain.toml"]
      assert root["Cargo.toml"] =~ ~s(members = ["crates/app"])
      assert root["Cargo.toml"] =~ "[profile." or spec.cargo.profiles == []
      refute both["Cargo.toml"] =~ "[profile."
      assert root["rust-toolchain.toml"] =~ ~s(channel = "#{spec.toolchain}")

      assert Map.has_key?(web, "src/bin/web.rs")
      refute Map.has_key?(web, "src/bin/desktop.rs")
      assert Map.has_key?(desktop, "src/bin/desktop.rs")
      refute Map.has_key?(desktop, "src/bin/web.rs")

      assert both["Cargo.toml"] =~ ~s(name = "app")
      assert root["Cargo.lock"] =~ ~s(name = "app")
      assert both["Cargo.toml"] =~ spec.dependency

      assert_framework_entrypoints(name, both, root)

      assert both["Cargo.toml"] =~
               ~s(wasm-bindgen = "=#{Rekindle.Toolchain.wasm_bindgen_version()}")

      for rendered <- [both, web, desktop] do
        refute Enum.any?(rendered, fn {_path, source} -> source =~ ~r/rekindle/i end)
      end

      assert both["src/lib.rs"] != ""
      assert both["src/bin/web.rs"] =~ "app::"
      assert both["src/bin/desktop.rs"] =~ "app::"

      for {destination, source} <- Client.assets(module, "crates/app") do
        assert String.starts_with?(destination, "crates/app/")
        assert File.regular?(source)
      end
    end
  end

  test "names the client package after the configured client directory" do
    for {_name, module} <- @plugins do
      rendered = render!(module, [:web, :desktop], "apps/editor-ui")
      client = client_files(rendered, "apps/editor-ui")
      root = root_files(rendered, "apps/editor-ui")

      assert root["Cargo.toml"] =~ ~s(members = ["apps/editor-ui"])
      assert client["Cargo.toml"] =~ ~s(name = "editor-ui")
      assert client["src/bin/desktop.rs"] =~ "editor_ui::"
      refute client["src/bin/desktop.rs"] =~ ~r/\bapp::/

      names =
        Regex.scan(~r/\[\[package\]\]\nname = "([^"]+)"\nversion = "([^"]+)"/, root["Cargo.lock"])
        |> Enum.map(fn [_match, name, _version] -> name end)

      assert "editor-ui" in names
      refute "app" in names
      assert names == Enum.sort(names)
    end
  end

  test "rejects a client package name that collides with a dependency" do
    lockfile = """
    version = 4

    [[package]]
    name = "app"
    version = "0.1.0"

    [[package]]
    name = "log"
    version = "0.4.0"
    source = "registry+https://github.com/rust-lang/crates.io-index"
    """

    assert {:error, message} = Client.rename(lockfile, "log")
    assert message =~ "dependency"
  end

  test "keeps host and graphics requirements with each plugin" do
    assert %{web: %{graphics: :webgl2, host: "", style: gpui_style}} =
             Plugin.spec(Rekindle.Plugin.GPUI)

    assert gpui_style =~ "body > canvas"
    assert gpui_style =~ "touch-action: none"

    assert %{web: %{graphics: :webgl2, host: egui_host, style: egui_style}} =
             Plugin.spec(Rekindle.Plugin.Egui)

    assert egui_host == ~s(<canvas id="the_canvas_id"></canvas>)
    assert egui_style =~ "#the_canvas_id"
    assert egui_style =~ "width: 100%"

    assert %{web: %{graphics: :webgl2, host: slint_host, style: slint_style}} =
             Plugin.spec(Rekindle.Plugin.Slint)

    assert slint_host =~ ~s(id="canvas")
    assert slint_style =~ "#canvas"
    assert slint_style =~ "height: 100%"

    for {_name, module} <- @plugins do
      %{web: %{host: host, style: style}} = Plugin.spec(module)
      assert Rekindle.Phoenix.web_host(module) == host
      assert Rekindle.Phoenix.web_style(module) == style
      refute host =~ ~r/rekindle/i
      refute style =~ ~r/rekindle/i
    end

    assert Rekindle.Phoenix.web_host(Rekindle.Plugin.GPUI) == ""

    assert Rekindle.Phoenix.web_host(Rekindle.Plugin.Egui) ==
             ~s(<canvas id="the_canvas_id"></canvas>)

    assert Rekindle.Phoenix.web_host(Rekindle.Plugin.Slint) == ~s(<canvas id="canvas"></canvas>)
    assert Rekindle.Phoenix.web_host(Rekindle.Plugin.Iced) == ""
  end

  @tag :plugin_matrix
  test "generated clients compile for every target selection" do
    for {name, module} <- selected_plugins() do
      for targets <- [[:web], [:desktop], [:web, :desktop]] do
        root = tmp_dir("#{name}-#{Enum.join(targets, "-")}")
        write(root, render!(module, targets))
        copy_assets(root, module)
        commit_generated_client!(root)
        dependency_names = cargo_dependency_names!(root)

        assert Plugin.spec(module).dependency in dependency_names
        refute Enum.any?(dependency_names, &String.starts_with?(&1, "rekindle"))

        if name == :slint do
          assert_slint_versions!(root)
        end

        cargo_fmt!(root)
        cargo_test!(root)

        if :web in targets,
          do: cargo_check!(root, "web", "wasm32-unknown-unknown")

        if :desktop in targets,
          do: cargo_check!(root, "desktop", desktop_target!())

        assert git_status!(root) == ""
      end
    end
  end

  @tag timeout: 1_800_000
  @tag :plugin_matrix
  test "packages Web and desktop generations for every built-in plugin" do
    previous = Application.get_env(:rekindle_plugin_matrix_test, Rekindle)

    on_exit(fn ->
      if previous do
        Application.put_env(:rekindle_plugin_matrix_test, Rekindle, previous)
      else
        Application.delete_env(:rekindle_plugin_matrix_test, Rekindle)
      end
    end)

    for {name, module} <- selected_plugins() do
      root = tmp_dir("#{name}-package")
      package = "app"
      write(root, render!(module, [:web, :desktop]))
      copy_assets(root, module)

      Application.put_env(:rekindle_plugin_matrix_test, Rekindle,
        plugin: module,
        targets: [
          web: [package: package, binary: "web", features: ["web"]],
          desktop: [package: package, binary: "desktop", features: ["desktop"]]
        ]
      )

      cargo = rustup_tool!(root, "cargo")
      {rustc, 0} = System.cmd("rustup", ["which", "rustc"], cd: root)

      environment =
        System.get_env()
        |> Map.put(
          "CARGO_TARGET_DIR",
          Path.join(System.tmp_dir!(), "rekindle-plugin-package-target")
        )
        |> Map.put("CARGO_TERM_COLOR", "never")
        |> Map.put("RUSTC", String.trim(rustc))

      options = [
        otp_app: :rekindle_plugin_matrix_test,
        project_root: root,
        cargo: cargo,
        rustc: String.trim(rustc),
        env: environment,
        timeout: 600_000
      ]

      assert {:ok, web} = Rekindle.build(:web, Keyword.put(options, :profile, :release))
      assert web.metadata.package == package
      assert web.metadata.rust_target == "wasm32-unknown-unknown"
      assert File.regular?(web.artifact)

      assert {:ok, desktop} = Rekindle.build(:desktop, options)
      assert desktop.metadata.package == package
      assert desktop.metadata.rust_target == desktop_target!()
      assert File.regular?(desktop.artifact)
      assert File.regular?(desktop.metadata.manifest)
    end
  end

  defp render!(plugin, targets, client_path \\ "crates/app") do
    {:ok, files} = Client.render(plugin, targets, client_path)
    files
  end

  defp client_files(files, client_path \\ "crates/app") do
    prefix = client_path <> "/"

    for {path, contents} <- files, String.starts_with?(path, prefix), into: %{} do
      {String.replace_prefix(path, prefix, ""), contents}
    end
  end

  defp root_files(files, client_path \\ "crates/app") do
    prefix = client_path <> "/"

    for {path, contents} <- files,
        not String.starts_with?(path, prefix),
        into: %{},
        do: {path, contents}
  end

  defp copy_assets(root, module) do
    for {destination, source} <- Client.assets(module, "crates/app") do
      path = Path.join(root, destination)
      File.mkdir_p!(Path.dirname(path))
      File.cp!(source, path)
    end
  end

  defp write(root, files) do
    Enum.each(files, fn {relative, contents} ->
      path = Path.join(root, relative)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, contents)
    end)
  end

  defp assert_framework_entrypoints(:gpui, files, _root) do
    assert files["Cargo.toml"] =~
             ~s(gpui-kit = { version = "0.12.0", default-features = false, features = ["gpui-fast", "component", "assets", "x11"] })

    assert files["Cargo.toml"] =~ ~s(features = ["gpui-fast", "test-support"])
    assert files["src/bin/web.rs"] =~ "use std::cell::OnceCell;"
    assert files["src/bin/web.rs"] =~ "gpui_kit::platform::web_init();"
    assert files["src/bin/web.rs"] =~ "gpui_kit::platform::single_threaded_web().run_embedded"
    assert files["src/bin/web.rs"] =~ "IBMPlexSans-Regular.ttf"
    assert files["src/bin/web.rs"] =~ ".add_fonts("
    assert files["src/bin/desktop.rs"] =~ "gpui_kit::application()"
    assert files["src/lib.rs"] =~ "Label::new"
    assert files["src/lib.rs"] =~ "Button::new"
    assert files["src/lib.rs"] =~ "#[gpui_kit::test]"
    assert files["assets/fonts/OFL.txt"] =~ "SIL Open Font License"
  end

  defp assert_framework_entrypoints(:egui, files, _root) do
    assert files["Cargo.toml"] =~
             ~s(features = ["default_fonts", "glow", "persistence", "wayland", "x11"])

    assert files["src/bin/web.rs"] =~ "use wasm_bindgen::JsCast;"
    assert files["src/bin/web.rs"] =~ "eframe::WebRunner::new()"
    assert files["src/bin/desktop.rs"] =~ "eframe::run_native("
    assert files["src/lib.rs"] =~ "pub use app::TemplateApp;"
    assert files["src/app.rs"] =~ ~S|ui.heading("eframe template");|
    assert files["src/app.rs"] =~ ~S|ui.text_edit_singleline(&mut self.label)|
    assert files["src/app.rs"] =~ "egui::Slider::new"
    assert files["Cargo.toml"] =~ ~s(egui_kittest = { version = "=0.38.0")
    assert files["src/app.rs"] =~ "Harness::new_eframe"
  end

  defp assert_framework_entrypoints(:slint, files, root) do
    assert files["Cargo.toml"] =~
             ~s(features = ["compat-1-2", "renderer-femtovg", "backend-winit", "std"])

    assert files["Cargo.toml"] =~ ~s(slint = "=1.19.1")
    assert files["Cargo.toml"] =~ ~s(i-slint-backend-winit = "=1.19.1")
    assert files["Cargo.toml"] =~ ~s(slint-build = "=1.19.1")
    assert root["Cargo.lock"] =~ ~r/name = "slint"\nversion = "1\.19\.1"/
    assert root["Cargo.lock"] =~ ~r/name = "slint-build"\nversion = "1\.19\.1"/
    assert files["build.rs"] =~ ~S|slint_build::compile("ui/app-window.slint")|
    assert files["src/lib.rs"] =~ "slint::include_modules!();"
    assert files["src/lib.rs"] =~ "AppWindow::new()"
    assert files["src/bin/web.rs"] =~ "OnceCell"
    assert files["src/bin/web.rs"] =~ "::create()"
    assert files["src/bin/web.rs"] =~ ".show()"
    assert files["src/bin/web.rs"] =~ ".with_spawn_event_loop(true)"
    assert files["src/bin/web.rs"] =~ "slint::platform::set_platform"
    assert files["src/bin/web.rs"] =~ "slint::run_event_loop()"
    assert files["src/bin/desktop.rs"] =~ "::run()"
    assert files["ui/app-window.slint"] =~ "Counter: \\{root.counter}"
    assert files["ui/app-window.slint"] =~ ~s(text: "Increase value";)
    assert files["Cargo.toml"] =~ ~s(i-slint-backend-testing = "=1.19.1")
    assert files["src/lib.rs"] =~ "i_slint_backend_testing::init_no_event_loop"
  end

  defp assert_framework_entrypoints(:iced, files, _root) do
    assert files["Cargo.toml"] =~ ~s(iced = "=0.14.0")

    assert files["Cargo.toml"] =~
             ~s(features = ["wgpu", "webgl", "fira-sans"])

    assert files["src/bin/web.rs"] =~ "wasm_bindgen(start)"
    assert files["src/bin/desktop.rs"] =~ "app::run()"
    assert files["src/lib.rs"] =~ "iced::run(Counter::update, Counter::view)"
    assert files["src/lib.rs"] =~ ~S|button("Increment").on_press(Message::Increment)|
    assert files["src/lib.rs"] =~ ~S|button("Decrement").on_press(Message::Decrement)|
    assert files["Cargo.toml"] =~ ~s(iced_test = "=0.14.0")
    assert files["src/lib.rs"] =~ "iced_test::simulator"
  end

  defp cargo_check!(root, target, triple) do
    cargo = rustup_tool!(root, "cargo")
    {rustc, 0} = System.cmd("rustup", ["which", "rustc"], cd: root)

    {output, status} =
      System.cmd(
        String.trim(cargo),
        ["check", "--locked", "--target", triple, "--bin", target, "--features", target],
        cd: root,
        env: [
          {"CARGO_TARGET_DIR", Path.join(System.tmp_dir!(), "rekindle-plugin-target")},
          {"CARGO_TERM_COLOR", "never"},
          {"RUSTC", String.trim(rustc)}
        ],
        stderr_to_stdout: true
      )

    assert status == 0,
           "cargo check failed for #{Path.basename(root)} #{target}:\n#{output}"
  end

  defp cargo_test!(root) do
    cargo = rustup_tool!(root, "cargo")
    {rustc, 0} = System.cmd("rustup", ["which", "rustc"], cd: root)
    {rustdoc, 0} = System.cmd("rustup", ["which", "rustdoc"], cd: root)
    toolchain = cargo |> Path.dirname() |> Path.dirname() |> Path.basename()

    {output, status} =
      System.cmd(cargo, ["test", "--locked"],
        cd: root,
        env: [
          {"CARGO_TARGET_DIR",
           Path.join(System.tmp_dir!(), "rekindle-plugin-test-target-#{toolchain}")},
          {"CARGO_TERM_COLOR", "never"},
          {"RUSTC", String.trim(rustc)},
          {"RUSTDOC", String.trim(rustdoc)}
        ],
        stderr_to_stdout: true
      )

    assert status == 0,
           "cargo test failed for #{Path.basename(root)}:\n#{output}"
  end

  defp commit_generated_client!(root) do
    git!(root, ["init", "--quiet"])
    git!(root, ["config", "user.email", "rekindle-test@example.invalid"])
    git!(root, ["config", "user.name", "Rekindle Test"])
    git!(root, ["add", "."])
    git!(root, ["commit", "--quiet", "-m", "generated client"])
  end

  defp git_status!(root) do
    {output, 0} = System.cmd("git", ["status", "--porcelain"], cd: root)
    output
  end

  defp git!(root, arguments) do
    {output, status} = System.cmd("git", arguments, cd: root, stderr_to_stdout: true)
    assert status == 0, "git #{Enum.join(arguments, " ")} failed:\n#{output}"
  end

  defp cargo_dependency_names!(root) do
    {output, 0} =
      System.cmd(rustup_tool!(root, "cargo"), ["metadata", "--format-version", "1", "--no-deps"],
        cd: root,
        stderr_to_stdout: true
      )

    output
    |> Jason.decode!()
    |> Map.fetch!("packages")
    |> List.first()
    |> Map.fetch!("dependencies")
    |> Enum.map(&Map.fetch!(&1, "name"))
  end

  defp assert_slint_versions!(root) do
    {output, status} =
      System.cmd(rustup_tool!(root, "cargo"), ["metadata", "--format-version", "1", "--locked"],
        cd: root
      )

    assert status == 0, "cargo metadata failed for generated Slint client"

    packages =
      output
      |> Jason.decode!()
      |> Map.fetch!("packages")
      |> Enum.filter(fn package ->
        package["name"] in ["slint", "slint-build", "slint-macros"] or
          String.starts_with?(package["name"], "i-slint-")
      end)

    assert Enum.any?(packages, &(&1["name"] == "slint"))
    assert Enum.any?(packages, &(&1["name"] == "slint-build"))

    assert Enum.all?(packages, &(&1["version"] == "1.19.1")),
           "generated Slint client resolved unexpected versions: #{inspect(packages)}"
  end

  defp cargo_fmt!(root) do
    {output, status} =
      System.cmd(rustup_tool!(root, "cargo"), ["fmt", "--all", "--", "--check"],
        cd: root,
        stderr_to_stdout: true
      )

    assert status == 0, "generated Rust is not formatted:\n#{output}"
  end

  defp rustup_tool!(root, tool) do
    {path, 0} = System.cmd("rustup", ["which", tool], cd: root)
    String.trim(path)
  end

  defp selected_plugins do
    case System.get_env("REKINDLE_PLUGIN") do
      nil ->
        @plugins

      selected ->
        case Enum.find(@plugins, fn {name, _module} -> Atom.to_string(name) == selected end) do
          nil -> raise "unknown REKINDLE_PLUGIN: #{selected}"
          plugin -> [plugin]
        end
    end
  end

  defp desktop_target! do
    {:ok, target} = Rekindle.Toolchain.host_target()
    assert {:ok, ^target} = Rekindle.Toolchain.target(:desktop)
    target
  end

  defp tmp_dir(name) do
    path =
      Path.join(
        System.tmp_dir!(),
        "rekindle-#{name}-#{System.pid()}-#{random_token()}"
      )

    File.mkdir_p!(path)
    on_exit(fn -> File.rm_rf!(path) end)
    path
  end

  defp random_token do
    12
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end
end
