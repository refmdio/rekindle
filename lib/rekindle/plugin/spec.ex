defmodule Rekindle.Plugin.Spec do
  @moduledoc """
  Declarative requirements for one Rust UI plugin.

  The spec describes client generation and browser hosting. Rekindle retains
  ownership of Cargo execution, development processes, and artifact
  publication.

  `files` and `entries` map destinations relative to the client package to
  sources below `source`. `lockfile` names a `Cargo.lock` below `source` that
  was generated for a client package named `"app"`. Rekindle installs it at the
  workspace root and renames that package to match the client directory.
  `assets` maps binary files, such as fonts, in the same way as `files`. They
  are copied byte for byte by `mix rekindle.assets`, which the installer runs
  after writing the text files.
  """

  alias Rekindle.Plugin.Cargo

  defmodule Web do
    @moduledoc "Browser host requirements declared by a plugin."

    @enforce_keys [:graphics, :host, :style]
    defstruct [:graphics, :host, :style]

    @type t :: %__MODULE__{
            graphics: :webgpu | :webgl2,
            host: String.t(),
            style: String.t()
          }
  end

  @type target :: :web | :desktop
  @type file_map :: %{required(String.t()) => String.t()}

  @enforce_keys [
    :name,
    :dependency,
    :source,
    :files,
    :entries,
    :cargo,
    :toolchain,
    :web
  ]
  defstruct [
    :name,
    :dependency,
    :source,
    :files,
    :entries,
    :cargo,
    :toolchain,
    :web,
    :lockfile,
    assets: %{}
  ]

  @type t :: %__MODULE__{
          name: String.t(),
          dependency: String.t(),
          source: Rekindle.Priv.source(),
          files: file_map(),
          entries: %{required(target()) => String.t()},
          cargo: Cargo.t(),
          toolchain: String.t(),
          web: Web.t(),
          lockfile: String.t() | nil,
          assets: file_map()
        }
end
