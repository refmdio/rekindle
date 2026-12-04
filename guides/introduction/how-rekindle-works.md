# How Rekindle Works

Rekindle makes Mix the entry point for a Rust UI project without replacing
Cargo. Elixir owns installation, target selection, development supervision, and
artifact publication. Cargo owns Rust dependencies, compilation, profiles,
target directories, and incremental caches.

## Application-owned client

Installation creates a Cargo workspace at the root of the Elixir application,
with the client package in `crates/app`:

```text
Cargo.toml               # workspace members and build profiles
Cargo.lock
rust-toolchain.toml      # pinned Rust release and targets
crates/
└── app/
    ├── Cargo.toml
    ├── build.rs         # Slint build script, when selected
    ├── assets/          # bundled fonts, when selected
    ├── public/
    ├── ui/              # Slint UI sources, when selected
    └── src/
        ├── app.rs       # eframe application, when selected
        ├── lib.rs
        └── bin/
            ├── web.rs
            └── desktop.rs
```

The application owns and edits this workspace. Rekindle does not hide it behind
a global cache or a generated dependency. Other crates, such as shared domain
logic, can be added to the workspace next to the client. The client location
can be changed with the `:client_path` option; see
[Configuration](../features/configuration.md).

Shared UI and application logic remains outside the target binaries. GPUI and
Iced keep it in `src/lib.rs` of the client package, eframe uses `src/app.rs`,
and Slint uses `ui/app-window.slint` with bindings in `src/lib.rs`. The
binaries under `src/bin` select the browser or native platform and call that
shared code. Cargo features let one crate include only the platform
dependencies required for each target.

## Development and release

In development, Rekindle owns the workspace watcher, Cargo builders, and
selected target runtime. The `Rekindle.DevServer` Plug starts Web development on the
first request and serves successful generations, so the normal Phoenix command
remains `mix phx.server`. `mix rekindle.dev` provides the same runtime without
an HTTP server and is the entry point for desktop development, which starts and
replaces the selected native process.

For production, Rekindle runs the configured Cargo release profile and
publishes an immutable Web generation or a desktop executable and manifest.
The resulting artifacts belong to the host application's ordinary deployment
or packaging process.
