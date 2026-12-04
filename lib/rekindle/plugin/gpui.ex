defmodule Rekindle.Plugin.GPUI do
  @moduledoc "Built-in GPUI support."

  @behaviour Rekindle.Plugin

  alias Rekindle.Plugin.{Cargo, Spec}
  alias Rekindle.Plugin.Cargo.Dependency

  @gpui_kit_version "0.12.0"

  @impl true
  def name, do: "gpui"

  @impl true
  def spec(_options) do
    %Spec{
      name: name(),
      dependency: "gpui-kit",
      source: {:rekindle, "templates/client/gpui"},
      lockfile: "Cargo.lock",
      files: %{
        "src/lib.rs" => "src/lib.rs",
        "assets/fonts/OFL.txt" => "assets/fonts/OFL.txt"
      },
      assets: %{
        "assets/fonts/IBMPlexSans-Regular.ttf" => "assets/fonts/IBMPlexSans-Regular.ttf"
      },
      entries: %{
        web: "src/bin/web.rs",
        desktop: "src/bin/desktop.rs"
      },
      cargo: %Cargo{
        dependencies: [
          %Dependency{
            name: "gpui-kit",
            version: @gpui_kit_version,
            default_features: false,
            features: ["gpui-fast", "component", "assets", "x11"]
          }
        ],
        dev_dependencies: [
          %Dependency{
            name: "gpui-kit",
            version: @gpui_kit_version,
            default_features: false,
            features: ["gpui-fast", "test-support"]
          }
        ],
        target_dependencies: [
          {"cfg(target_arch = \"wasm32\")",
           [
             %Dependency{
               name: "wasm-bindgen",
               version: "=#{Rekindle.Toolchain.wasm_bindgen_version()}"
             }
           ]}
        ],
        profiles: [
          {"dev", debug: "limited"},
          {"release", lto: "thin"}
        ]
      },
      toolchain: "1.100.1",
      web: %Spec.Web{
        graphics: :webgl2,
        host: "",
        style: """
        * {
          box-sizing: border-box;
        }

        html,
        body {
          margin: 0;
          padding: 0;
          width: 100%;
          height: 100%;
          overflow: hidden;
        }

        body > canvas {
          display: block;
          width: 100%;
          height: 100%;
          touch-action: none;
          outline: none;
          -webkit-user-select: none;
          user-select: none;
        }
        """
      }
    }
  end
end
