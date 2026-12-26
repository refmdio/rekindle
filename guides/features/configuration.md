# Configuration

Rekindle uses the host application's standard Elixir configuration:

```elixir
config :my_app, Rekindle,
  plugin: Rekindle.Plugin.GPUI,
  targets: [
    web: [],
    desktop: []
  ]
```

## Top-level options

- `:plugin` — required; a module implementing `Rekindle.Plugin`, or a
  `{module, options}` tuple. Rekindle includes `Rekindle.Plugin.GPUI`,
  `Rekindle.Plugin.Egui`, `Rekindle.Plugin.Slint`, and
  `Rekindle.Plugin.Iced`.
- `:targets` — required; a non-empty keyword list containing `:web`,
  `:desktop`, or both.
- `:public_dir` — Web release publication root. Defaults to `"priv/static"`;
  another location must be an absolute path.
- `:client_path` — location of the Rust client package, relative to the
  project root. Defaults to `"crates/app"`. Its last segment is the Cargo
  package name, so it must start with a letter and contain only letters,
  digits, `_`, and `-`. The installer accepts the same value as
  `--client-path`.

The project root holds the Cargo workspace (`Cargo.toml`, `Cargo.lock`, and
`rust-toolchain.toml`), and Rekindle runs Cargo from there. Web release output
is published below `<public_dir>/rekindle/`.

## Target options

Each target accepts:

- `:features` — Cargo features enabled for the target. Defaults to the target
  name (`"web"` or `"desktop"`). Set `features: []` explicitly when the Cargo
  target does not require a feature.
- `:package` — Cargo package name. Defaults to the package at `:client_path`,
  or to the only package of the workspace.
- `:binary` — Cargo binary name when it cannot be selected from the target
  entry.
- `:profiles` — Cargo profile names for Rekindle's `:dev` and `:release`
  modes. Defaults to `[dev: "dev", release: "release"]`.
- `:workers` — Web-only auxiliary WebAssembly workers keyed by a safe URL
  segment. Each worker accepts `:package`, `:binary`, `:features`, and
  `:wasm_opt`; its features default to `["web"]`, and `:wasm_opt` inherits the
  parent `:web` target setting unless overridden.
- `:wasm_opt` — Web-only release optimization using Binaryen's `wasm-opt`.
  Defaults to `false`. Set `wasm_opt: true` to optimize release WebAssembly
  binaries with Rekindle's default `-Oz` flag set, or
  `wasm_opt: [args: [...]]` to supply explicit `wasm-opt` flags (excluding
  `-o` / `--output`). Development builds never run `wasm-opt`.

For example:

```elixir
config :my_app, Rekindle,
  plugin: Rekindle.Plugin.Egui,
  targets: [
    web: [
      package: "editor_client",
      binary: "web",
      features: ["web"],
      profiles: [dev: "dev", release: "release"]
    ],
    desktop: [
      package: "editor_client",
      binary: "desktop",
      features: ["desktop"],
      profiles: [dev: "dev", release: "release"]
    ]
  ]
```

`mix rekindle.doctor` validates the effective configuration and Cargo metadata
without changing the project.

## Auxiliary Web workers

Configure a dedicated Rust binary when browser APIs require a Web Worker:

```elixir
config :my_app, Rekindle,
  plugin: Rekindle.Plugin.GPUI,
  targets: [
    web: [
      package: "editor_client",
      workers: [
        storage: [
          package: "storage_worker",
          binary: "storage-worker",
          features: ["web"],
          wasm_opt: [args: ["-Os", "--strip-debug"]]
        ]
      ]
    ]
  ]
```

Rekindle builds each worker for `wasm32-unknown-unknown`, runs wasm-bindgen,
and publishes it in the same immutable generation as the main module. The
generated entry module exports a frozen `workers` object whose values are
module URL strings. It also exposes the same object at
`globalThis[Symbol.for("rekindle.workers")]` for Rust applications that start
through the default module export.
