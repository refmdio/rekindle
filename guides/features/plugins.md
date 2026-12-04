# Plugins

Rekindle provides client templates for GPUI, egui/eframe, Slint, and Iced. A
plugin selects the Rust dependencies, platform bootstrap code, browser
host, Web shell CSS, and graphics backend expected by the generated client. The
installer makes that shell the Phoenix root layout's primary surface, so Web
and desktop start with the same shared Rust UI.

## GPUI

```console
mix igniter.install rekindle --plugin gpui --targets web,desktop
```

The generated client uses [GPUI Kit](https://gpui-kit.com) with its GPUI Fast
backend, which builds for both targets with a stable Rust release. The browser
target uses WebGPU when available and WebGL2 otherwise, and creates its own
canvas. Rekindle installs the full-page canvas rules used by GPUI Web's
examples.

The browser has no font database, so the client bundles IBM Plex Sans, GPUI's
default interface font, under `assets/fonts` and loads it before opening the
window. Add the fonts your interface uses in the same way.

## egui/eframe

```console
mix igniter.install rekindle --plugin egui --targets web,desktop
```

The generated Web entry mounts eframe into a canvas and uses WebGL2. The desktop
entry uses eframe's native runtime. The shared `TemplateApp` lives in
`src/app.rs`, following the official eframe template layout.
The generated Web shell uses the official template's full-page canvas layout.

## Slint

```console
mix igniter.install rekindle --plugin slint --targets web,desktop
```

The generated Web entry mounts Slint into a canvas and uses WebGL2. The desktop
entry uses Slint's native runtime. The generated `build.rs` compiles
`ui/app-window.slint`, while `src/lib.rs` connects the component's
callbacks for both targets. The generated Web shell gives the shared Slint
window the complete browser surface.

## Iced

```console
mix igniter.install rekindle --plugin iced --targets web,desktop
```

The generated client follows Iced's counter example and shares its state,
messages, update logic, and view between Web and desktop. The browser target
uses Iced's WebGL renderer, while the desktop target uses Iced's native
runtime.

## Shared UI code

Every plugin keeps one shared application implementation for Web and
desktop. Paths below are relative to the client package. GPUI and Iced use
`src/lib.rs`; eframe follows its official `src/app.rs` plus `src/lib.rs`
layout; Slint keeps its UI in `ui/app-window.slint` with shared Rust bindings
in `src/lib.rs`.
The `web` and `desktop` binaries contain platform startup code only.
Target-specific behavior can be selected with the generated Cargo features.

Re-running the installer preserves the generated Cargo workspace. The installer
never overwrites existing files.

## External plugins

A plugin implements `Rekindle.Plugin` and returns a declarative
`Rekindle.Plugin.Spec`. Its Rust and UI sources remain ordinary files in the
plugin package's OTP `priv` directory:

```elixir
defmodule MyUi.RekindlePlugin do
  @behaviour Rekindle.Plugin

  @impl true
  def name, do: "my-ui"

  @impl true
  def spec(_options) do
    %Rekindle.Plugin.Spec{
      name: name(),
      dependency: "my-ui",
      source: {:my_ui_rekindle, "templates/client"},
      files: %{"src/lib.rs" => "src/lib.rs"},
      entries: %{
        web: "src/bin/web.rs",
        desktop: "src/bin/desktop.rs"
      },
      cargo: %Rekindle.Plugin.Cargo{
        dependencies: [
          %Rekindle.Plugin.Cargo.Dependency{name: "my-ui", version: "1.0"}
        ]
      },
      toolchain: "1.100.0",
      web: %Rekindle.Plugin.Spec.Web{
        graphics: :webgl2,
        host: "",
        style: ""
      }
    }
  end
end
```

The plugin package can expose its own Igniter task and delegate installation:

```elixir
Rekindle.Install.run(igniter,
  plugin: MyUi.RekindlePlugin,
  targets: [:web, :desktop]
)
```

`files` and `entries` map paths in the client package to sources below
`source`. Two optional fields complete a spec:

- `lockfile` names a `Cargo.lock` generated for a client package named `app`.
  Rekindle installs it at the workspace root, renaming that package to match
  the client directory, so that new projects resolve the dependency versions
  the plugin was tested with.
- `assets` maps binary files, such as fonts, in the same way as `files`. The
  installer copies them byte for byte with `mix rekindle.assets` after writing
  the text files.

Entry files call the client library as `app::...`; Rekindle substitutes the
client package's crate name.

Plugins declare requirements only. Cargo execution, file watching, process
management, Phoenix delivery, and artifact publication remain owned by
Rekindle.
