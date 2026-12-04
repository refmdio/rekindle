if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.Rekindle.Install do
    @shortdoc "Install Rekindle and generate its Rust client"
    @moduledoc """
    Installs Rekindle through Igniter and generates its Rust client.

        mix igniter.install rekindle --plugin gpui --targets web,desktop

    Valid plugins are `gpui`, `egui`, `slint`, and `iced`. Targets can be
    `web`, `desktop`, or both. The installer creates a Cargo workspace at the
    project root with the client package at `crates/app`, or at the path given
    by `--client-path`, and does not overwrite existing files. When a Phoenix
    endpoint is present, it also installs the Phoenix Web integration.
    """

    use Igniter.Mix.Task

    @impl Igniter.Mix.Task
    def info(_argv, _composing_task) do
      %Igniter.Mix.Task.Info{
        group: :rekindle,
        example: "mix igniter.install rekindle --plugin gpui --targets web,desktop",
        schema: [plugin: :string, targets: :csv, client_path: :string]
      }
    end

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      Rekindle.Install.run(igniter, igniter.args.options)
    end
  end
else
  defmodule Mix.Tasks.Rekindle.Install do
    @shortdoc "Install Rekindle and generate its Rust client"
    @moduledoc false

    use Mix.Task

    @impl Mix.Task
    def run(_argv) do
      Mix.raise("rekindle.install requires Igniter; run mix igniter.install rekindle")
    end
  end
end
