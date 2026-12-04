defmodule Rekindle.WebBuildTest do
  use ExUnit.Case, async: false

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "rekindle-web-build-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(Path.join(root, "crates/app/src/bin"))
    File.write!(Path.join(root, "crates/app/Cargo.toml"), "[package]\nname = \"fixture_ui\"\n")
    File.write!(Path.join(root, "crates/app/src/bin/web.rs"), "fn main() {}\n")

    Application.put_env(:rekindle_web_build_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [web: [features: ["web"]]]
    )

    on_exit(fn ->
      Application.delete_env(:rekindle_web_build_test, Rekindle)
      File.rm_rf!(root)
    end)

    %{root: root}
  end

  test "publishes and selects a complete development generation", %{root: root} do
    File.mkdir_p!(Path.join(root, "crates/app/public/images"))
    File.write!(Path.join(root, "crates/app/public/images/icon.txt"), "icon")
    tools = fake_tools(root, "first")

    assert {:ok, first} = build(root, tools)
    generation = first.metadata.generation
    generation_root = Path.dirname(first.artifact)

    assert generation =~ ~r/^[0-9a-f]{32}$/
    assert generation_root == Path.join([root, ".rekindle", "dev", "web", generation])
    assert File.read!(first.artifact) =~ "app_bg.wasm"
    assert File.read!(Path.join(generation_root, "app_bg.wasm")) == "wasm-first"
    assert File.read!(Path.join(generation_root, "images/icon.txt")) == "icon"

    assert read_json(Path.join(root, ".rekindle/dev/web-current.json")) == %{
             "generation" => generation
           }

    File.write!(tools.mode, "second")
    assert {:ok, second} = build(root, tools)
    assert second.metadata.generation != generation
    assert File.read!(second.artifact) =~ "second"

    File.write!(tools.mode, "third")
    assert {:ok, third} = build(root, tools)

    assert generation_directories(root) ==
             MapSet.new([
               generation,
               second.metadata.generation,
               third.metadata.generation
             ])
  end

  test "publishes release output and updates the selector last", %{root: root} do
    tools = fake_tools(root, "first")
    namespace = Path.join(root, "priv/static/rekindle")
    File.mkdir_p!(namespace)
    File.write!(Path.join(namespace, "keep.txt"), "keep")

    assert {:ok, first} = build(root, tools, profile: :release)
    assert first.artifact =~ "/priv/static/rekindle/web/"
    assert File.read!(Path.join(namespace, "keep.txt")) == "keep"

    refute File.exists?(
             Path.join([root, ".rekindle", "release", "web", first.metadata.generation])
           )

    entry = File.read!(Path.join(namespace, "entry.js"))
    assert entry =~ "// Rekindle generation: #{first.metadata.generation}"
    assert entry =~ ~s(import init from "./web/#{first.metadata.generation}/app.js";)
    refute entry =~ "/@rekindle"
    refute entry =~ "installConsoleForwarding"

    File.write!(tools.mode, "second")
    assert {:ok, second} = build(root, tools, profile: :release)
    refute second.metadata.generation == first.metadata.generation
    assert File.read!(Path.join(namespace, "entry.js")) =~ second.metadata.generation
    assert File.regular?(first.artifact)
    assert File.regular?(second.artifact)

    File.write!(tools.mode, "third")
    assert {:ok, third} = build(root, tools, profile: :release)

    assert release_generations(namespace) ==
             MapSet.new([
               first.metadata.generation,
               second.metadata.generation,
               third.metadata.generation
             ])

    assert File.regular?(first.artifact)
    assert File.regular?(second.artifact)
    assert File.regular?(third.artifact)
  end

  test "publishes release output below a configured public directory", %{root: root} do
    public_dir = Path.join(root, "public")

    Application.put_env(:rekindle_web_build_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [web: [features: ["web"]]],
      public_dir: public_dir
    )

    tools = fake_tools(root, "custom-public-dir")

    assert {:ok, result} = build(root, tools, profile: :release)
    assert result.artifact =~ "/public/rekindle/web/"
    assert File.regular?(Path.join(root, "public/rekindle/entry.js"))
    refute File.exists?(Path.join(root, "priv/static/rekindle"))
  end

  test "does not replace the current selector after an incomplete build", %{root: root} do
    tools = fake_tools(root, "first")
    assert {:ok, selected} = build(root, tools)
    selector = Path.join(root, ".rekindle/dev/web-current.json")
    selected_contents = File.read!(selector)

    File.write!(tools.mode, "missing-entry")

    assert {:error, %Rekindle.Web.Error{kind: :missing_entry}} = build(root, tools)
    assert File.read!(selector) == selected_contents
    assert File.regular?(selected.artifact)
  end

  test "rejects a public asset that collides with generated output", %{root: root} do
    File.mkdir_p!(Path.join(root, "crates/app/public"))
    File.write!(Path.join(root, "crates/app/public/app.js"), "collision")
    tools = fake_tools(root, "first")

    assert {:error, %Rekindle.Web.Error{kind: :asset_collision}} = build(root, tools)
  end

  test "publishes auxiliary Web workers with the main generation", %{root: root} do
    configure_workers()
    tools = fake_tools(root, "first", workers: ["storage"])

    assert {:ok, result} = build(root, tools)
    generation_root = Path.dirname(result.artifact)

    assert result.metadata.workers == [
             %{
               name: "storage",
               url: "workers/storage/worker.js",
               package: "fixture_ui",
               binary: "storage-worker"
             }
           ]

    assert File.regular?(Path.join(generation_root, "main.js"))
    assert File.regular?(Path.join(generation_root, "main_bg.wasm"))
    assert File.regular?(Path.join(generation_root, "workers/storage/worker.js"))
    assert File.regular?(Path.join(generation_root, "workers/storage/bindings.js"))
    assert File.regular?(Path.join(generation_root, "workers/storage/bindings_bg.wasm"))

    worker = File.read!(Path.join(generation_root, "workers/storage/worker.js"))
    assert worker == "import init from \"./bindings.js\";\n\nawait init();\n"

    wrapper = File.read!(result.artifact)
    assert wrapper =~ ~s(import init from "./main.js";)
    assert wrapper =~ ~s|"storage": new URL("workers/storage/worker.js", import.meta.url).href|
    assert wrapper =~ ~s|globalThis[Symbol.for("rekindle.workers")] = workers;|
    assert wrapper =~ "export const workers = Object.freeze"
    assert wrapper =~ "export default init;"
  end

  test "publishes auxiliary Web workers in release output", %{root: root} do
    configure_workers()
    tools = fake_tools(root, "first", workers: ["storage"])

    assert {:ok, result} = build(root, tools, profile: :release)
    generation_root = Path.dirname(result.artifact)

    assert result.artifact =~ "/priv/static/rekindle/web/"
    assert File.regular?(Path.join(generation_root, "main.js"))
    assert File.regular?(Path.join(generation_root, "main_bg.wasm"))
    assert File.regular?(Path.join(generation_root, "workers/storage/worker.js"))
    assert File.regular?(Path.join(generation_root, "workers/storage/bindings.js"))
    assert File.regular?(Path.join(generation_root, "workers/storage/bindings_bg.wasm"))

    entry = File.read!(Path.join(root, "priv/static/rekindle/entry.js"))
    assert entry =~ "// Rekindle generation: #{result.metadata.generation}"
    assert entry =~ ~s(import init from "./web/#{result.metadata.generation}/app.js";)
  end

  test "keeps no-worker output backward compatible", %{root: root} do
    tools = fake_tools(root, "first")

    assert {:ok, result} = build(root, tools)
    generation_root = Path.dirname(result.artifact)

    assert result.metadata.workers == []
    assert File.regular?(Path.join(generation_root, "app.js"))
    assert File.regular?(Path.join(generation_root, "app_bg.wasm"))
    refute File.exists?(Path.join(generation_root, "main.js"))
    refute File.exists?(Path.join(generation_root, "workers"))

    wrapper = File.read!(result.artifact)
    refute wrapper =~ "rekindle.workers"
    refute wrapper =~ "Object.freeze"
  end

  test "fails the whole generation when a worker build fails", %{root: root} do
    configure_workers()
    tools = fake_tools(root, "first", workers: ["storage"])
    File.write!(tools.mode, "missing-worker")

    assert {:error, %Rekindle.Web.Error{kind: :missing_worker}} = build(root, tools)
    refute File.exists?(Path.join(root, ".rekindle/dev/web-current.json"))
  end

  test "preserves the selected generation when a worker build fails", %{root: root} do
    configure_workers()
    tools = fake_tools(root, "first", workers: ["storage"])
    assert {:ok, selected} = build(root, tools)
    selector = Path.join(root, ".rekindle/dev/web-current.json")
    selected_contents = File.read!(selector)

    File.write!(tools.mode, "missing-worker")

    assert {:error, %Rekindle.Web.Error{kind: :missing_worker}} = build(root, tools)
    assert File.read!(selector) == selected_contents
    assert File.regular?(selected.artifact)
  end

  test "preserves the selected release generation when a worker build fails", %{root: root} do
    configure_workers()
    tools = fake_tools(root, "first", workers: ["storage"])
    assert {:ok, selected} = build(root, tools, profile: :release)
    selector = Path.join(root, "priv/static/rekindle/entry.js")
    selected_contents = File.read!(selector)

    File.write!(tools.mode, "missing-worker")

    assert {:error, %Rekindle.Web.Error{kind: :missing_worker}} =
             build(root, tools, profile: :release)

    assert File.read!(selector) == selected_contents
    assert File.regular?(selected.artifact)
  end

  test "rejects a public workers directory that collides with generated output", %{root: root} do
    configure_workers()
    File.mkdir_p!(Path.join(root, "crates/app/public/workers"))
    File.write!(Path.join(root, "crates/app/public/workers/keep.txt"), "keep")
    tools = fake_tools(root, "first", workers: ["storage"])

    assert {:error, %Rekindle.Web.Error{kind: :asset_collision}} = build(root, tools)
  end

  defp configure_workers do
    Application.put_env(:rekindle_web_build_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [web: [features: ["web"], workers: [storage: [binary: "storage-worker"]]]]
    )
  end

  defp build(root, tools, options \\ []) do
    Rekindle.build(
      :web,
      [
        otp_app: :rekindle_web_build_test,
        project_root: root,
        cargo: tools.cargo,
        env: tools.env
      ] ++ options
    )
  end

  defp fake_tools(root, mode, options \\ []) do
    mode_path = Path.join(root, "bindgen-mode")
    File.write!(mode_path, mode)

    env = %{
      "HOME" => Path.join(root, "home"),
      "XDG_CACHE_HOME" => Path.join(root, "cache")
    }

    cargo = Path.join(root, "fake-cargo")
    wasm_bindgen = Rekindle.Toolchain.wasm_bindgen_path("0.2.130", env)
    File.mkdir_p!(Path.dirname(wasm_bindgen))
    package_id = "fixture_ui 0.1.0"
    artifact = Path.join(root, "crates/app/target/wasm32-unknown-unknown/debug/web.wasm")

    worker_artifact =
      Path.join(root, "crates/app/target/wasm32-unknown-unknown/debug/storage-worker.wasm")

    targets =
      [
        %{
          "name" => "web",
          "kind" => ["bin"],
          "src_path" => Path.join(root, "crates/app/src/bin/web.rs")
        }
      ] ++
        Enum.map(Keyword.get(options, :workers, []), fn name ->
          %{
            "name" => name <> "-worker",
            "kind" => ["bin"],
            "src_path" => Path.join(root, "crates/app/src/bin/#{name}-worker.rs")
          }
        end)

    metadata =
      Jason.encode!(%{
        "packages" => [
          %{
            "id" => package_id,
            "name" => "fixture_ui",
            "manifest_path" => Path.join(root, "crates/app/Cargo.toml"),
            "targets" => targets,
            "dependencies" => [%{"name" => "gpui-kit"}]
          }
        ],
        "workspace_members" => [package_id],
        "workspace_root" => root,
        "target_directory" => Path.join(root, "crates/app/target")
      })

    compiler_artifact =
      Jason.encode!(%{
        "reason" => "compiler-artifact",
        "package_id" => package_id,
        "target" => %{"name" => "web", "kind" => ["bin"]},
        "filenames" => [artifact],
        "executable" => nil
      })

    worker_compiler_artifact =
      Jason.encode!(%{
        "reason" => "compiler-artifact",
        "package_id" => package_id,
        "target" => %{"name" => "storage-worker", "kind" => ["bin"]},
        "filenames" => [worker_artifact],
        "executable" => nil
      })

    write_executable(cargo, """
    #!/bin/sh
    if [ "$1" = "metadata" ]; then
      printf '%s\\n' '#{metadata}'
      exit 0
    fi
    binary=""
    while [ "$#" -gt 0 ]; do
      if [ "$1" = "--bin" ]; then
        binary="$2"
        break
      fi
      shift
    done
    mkdir -p '#{Path.dirname(artifact)}'
    if [ "$binary" = "storage-worker" ]; then
      printf 'wasm' > '#{worker_artifact}'
      printf '%s\\n' '#{worker_compiler_artifact}'
    else
      printf 'wasm' > '#{artifact}'
      printf '%s\\n' '#{compiler_artifact}'
    fi
    """)

    write_executable(wasm_bindgen, """
    #!/bin/sh
    if [ "$1" = "--version" ]; then
      echo "wasm-bindgen 0.2.130"
      exit 0
    fi
    out_name=""
    while [ "$#" -gt 0 ]; do
      if [ "$1" = "--out-dir" ]; then
        output="$2"
        shift 2
        continue
      fi
      if [ "$1" = "--out-name" ]; then
        out_name="$2"
        shift 2
        continue
      fi
      shift
    done
    mkdir -p "$output"
    mode=$(cat '#{mode_path}')
    if [ "$mode" = "missing-entry" ] && [ "$out_name" = "app" ]; then
      printf 'wasm' > "$output/${out_name}_bg.wasm"
      exit 0
    fi
    if [ "$mode" = "missing-worker" ] && [ "$out_name" = "bindings" ]; then
      exit 0
    fi
    printf "const wasm = new URL('${out_name}_bg.wasm', import.meta.url);\\n/* %s */\\nexport default async function init() { return wasm; }\\n" "$mode" > "$output/${out_name}.js"
    printf 'wasm-%s' "$mode" > "$output/${out_name}_bg.wasm"
    """)

    %{cargo: cargo, env: env, mode: mode_path}
  end

  defp write_executable(path, contents) do
    File.write!(path, contents)
    File.chmod!(path, 0o755)
  end

  defp generation_directories(root) do
    root
    |> Path.join(".rekindle/dev/web")
    |> File.ls!()
    |> Enum.filter(&(&1 =~ ~r/^[0-9a-f]{32}$/))
    |> MapSet.new()
  end

  defp release_generations(namespace) do
    namespace
    |> Path.join("web")
    |> File.ls!()
    |> Enum.filter(&(&1 =~ ~r/^[0-9a-f]{32}$/))
    |> MapSet.new()
  end

  defp read_json(path), do: path |> File.read!() |> Jason.decode!()
end
