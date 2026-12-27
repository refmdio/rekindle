defmodule Rekindle.BuildTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  setup do
    previous = Application.get_env(:rekindle_build_test, Rekindle)

    on_exit(fn ->
      if previous do
        Application.put_env(:rekindle_build_test, Rekindle, previous)
      else
        Application.delete_env(:rekindle_build_test, Rekindle)
      end
    end)

    root =
      Path.join(
        System.tmp_dir!(),
        "rekindle-build-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    %{root: root}
  end

  test "requires an owning OTP application" do
    assert {:error, %Rekindle.Build.Error{kind: :missing_otp_app}} =
             Rekindle.build(:web)
  end

  test "rejects unknown and disabled targets before invoking Cargo", %{root: root} do
    Application.put_env(:rekindle_build_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [desktop: [features: []]]
    )

    assert {:error, %Rekindle.Build.Error{kind: :unknown_target}} =
             Rekindle.build(:other, otp_app: :rekindle_build_test, project_root: root)

    assert {:error, %Rekindle.Build.Error{kind: :disabled_target}} =
             Rekindle.build(:web, otp_app: :rekindle_build_test, project_root: root)
  end

  test "returns a Cargo artifact without starting it", %{root: root} do
    File.mkdir_p!(Path.dirname(Path.join(root, "crates/app")))
    File.cp_r!("test/fixtures/cargo_project", Path.join(root, "crates/app"))

    Application.put_env(:rekindle_build_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [desktop: [features: [], profiles: [dev: "dev", release: "release"]]]
    )

    assert {:ok, %Rekindle.Build.Result{} = result} =
             Rekindle.build(:desktop,
               otp_app: :rekindle_build_test,
               project_root: root,
               profile: :release
             )

    assert result.target == :desktop
    assert result.profile == :release
    assert File.regular?(result.artifact)
    assert result.artifact =~ "/dist/rekindle/desktop/"
    assert Path.basename(result.artifact) == "application"
    assert File.regular?(result.metadata.manifest)
  end

  test "Mix build renders bounded Rust diagnostics", %{root: root} do
    File.mkdir_p!(Path.dirname(Path.join(root, "crates/app")))
    File.cp_r!("test/fixtures/cargo_project", Path.join(root, "crates/app"))
    marker = "\n[diagnostics truncated]"
    prefix_size = 64_000 - byte_size(marker)
    alignment = rem(prefix_size - 1, 4)
    assert rem(prefix_size - alignment, 4) == 1
    oversized = String.duplicate("a", alignment) <> String.duplicate("💥", 30_000)
    fake_bin = fake_diagnostic_cargo(root, oversized)
    previous_path = System.fetch_env!("PATH")

    previous = Application.get_env(:rekindle, Rekindle)

    on_exit(fn ->
      System.put_env("PATH", previous_path)

      if previous do
        Application.put_env(:rekindle, Rekindle, previous)
      else
        Application.delete_env(:rekindle, Rekindle)
      end
    end)

    Application.put_env(:rekindle, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [desktop: [features: []]]
    )

    System.put_env("PATH", fake_bin <> ":" <> previous_path)

    output =
      File.cd!(root, fn ->
        Mix.Task.reenable("rekindle.build")

        capture_io(:stderr, fn ->
          assert_raise Mix.Error, "cargo build failed with status 1", fn ->
            Mix.Tasks.Rekindle.Build.run(["desktop"])
          end
        end)
      end)

    assert output =~ "💥"
    assert output =~ "[diagnostics truncated]"
    assert String.valid?(output)
    assert byte_size(output) == 64_000
  end

  test "Mix build reports malformed Cargo messages as a controlled failure", %{root: root} do
    File.mkdir_p!(Path.dirname(Path.join(root, "crates/app")))
    File.cp_r!("test/fixtures/cargo_project", Path.join(root, "crates/app"))

    malformed =
      Jason.encode!(%{
        "reason" => "compiler-message",
        "message" => %{
          "level" => "error",
          "message" => "failed",
          "rendered" => "error: failed",
          "spans" => nil
        }
      })

    fake_bin = fake_output_cargo(root, malformed)
    previous_path = System.fetch_env!("PATH")
    previous = Application.get_env(:rekindle, Rekindle)

    on_exit(fn ->
      System.put_env("PATH", previous_path)

      if previous do
        Application.put_env(:rekindle, Rekindle, previous)
      else
        Application.delete_env(:rekindle, Rekindle)
      end
    end)

    Application.put_env(:rekindle, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [desktop: [features: []]]
    )

    System.put_env("PATH", fake_bin <> ":" <> previous_path)

    output =
      File.cd!(root, fn ->
        Mix.Task.reenable("rekindle.build")

        capture_io(:stderr, fn ->
          assert_raise Mix.Error, "cargo returned a malformed compiler-message message", fn ->
            Mix.Tasks.Rekindle.Build.run(["desktop"])
          end
        end)
      end)

    assert output =~ ~s("reason":"compiler-message")
  end

  test "dev Web builds skip wasm-opt even when enabled and not installed", %{root: root} do
    tools = setup_web_wasm_opt_fixture(root, workers: ["storage"])

    Application.put_env(:rekindle_build_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [
        web: [
          features: ["web"],
          wasm_opt: true,
          workers: [storage: [binary: "storage-worker"]]
        ]
      ]
    )

    assert {:ok, result} =
             Rekindle.build(:web,
               otp_app: :rekindle_build_test,
               project_root: root,
               profile: :dev,
               cargo: tools.cargo,
               env: tools.env
             )

    generation_root = Path.dirname(result.artifact)
    assert File.read!(Path.join(generation_root, "main_bg.wasm")) == "raw-wasm-main"

    assert File.read!(Path.join(generation_root, "workers/storage/bindings_bg.wasm")) ==
             "raw-wasm-bindings"

    refute File.exists?(tools.wasm_opt_trace)
  end

  test "release Web builds run wasm-opt with per-worker inheritance and overrides", %{root: root} do
    tools = setup_web_wasm_opt_fixture(root, workers: ["inherited", "custom", "disabled"])
    install_fake_wasm_opt(tools, :ok)

    Application.put_env(:rekindle_build_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [
        web: [
          features: ["web"],
          wasm_opt: true,
          workers: [
            inherited: [binary: "inherited-worker"],
            custom: [binary: "custom-worker", wasm_opt: [args: ["-Os", "--strip-debug"]]],
            disabled: [binary: "disabled-worker", wasm_opt: false]
          ]
        ]
      ]
    )

    assert {:ok, result} =
             Rekindle.build(:web,
               otp_app: :rekindle_build_test,
               project_root: root,
               profile: :release,
               cargo: tools.cargo,
               env: tools.env
             )

    generation_root = Path.dirname(result.artifact)
    assert File.read!(Path.join(generation_root, "main_bg.wasm")) == "opt:-Oz:raw-wasm-main"

    assert File.read!(Path.join(generation_root, "workers/inherited/bindings_bg.wasm")) ==
             "opt:-Oz:raw-wasm-bindings"

    assert File.read!(Path.join(generation_root, "workers/custom/bindings_bg.wasm")) ==
             "opt:-Os:raw-wasm-bindings"

    assert File.read!(Path.join(generation_root, "workers/disabled/bindings_bg.wasm")) ==
             "raw-wasm-bindings"

    invocations = tools.wasm_opt_trace |> File.read!() |> String.split("\n", trim: true)
    assert length(invocations) == 3
    assert Enum.at(invocations, 0) =~ "-Oz"
    assert Enum.at(invocations, 0) =~ "main_bg.wasm"
    assert Enum.at(invocations, 1) =~ "-Oz"
    assert Enum.at(invocations, 1) =~ "bindings_bg.wasm"
    assert Enum.at(invocations, 2) =~ "-Os --strip-debug"
    assert Enum.at(invocations, 2) =~ "bindings_bg.wasm"
  end

  test "release Web builds fail fast before Cargo when wasm-opt is missing", %{root: root} do
    tools = setup_web_wasm_opt_fixture(root, workers: ["storage"])

    Application.put_env(:rekindle_build_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [
        web: [
          features: ["web"],
          wasm_opt: false,
          workers: [storage: [binary: "storage-worker", wasm_opt: true]]
        ]
      ]
    )

    assert {:error, %Rekindle.Toolchain.Error{kind: :missing_wasm_opt}} =
             Rekindle.build(:web,
               otp_app: :rekindle_build_test,
               project_root: root,
               profile: :release,
               cargo: tools.cargo,
               env: tools.env
             )

    refute File.exists?(tools.cargo_trace)
  end

  test "release Web builds clean up temp files on wasm-opt failure and remove stale sidecars", %{
    root: root
  } do
    tools = setup_web_wasm_opt_fixture(root)
    install_fake_wasm_opt(tools, :ok)

    Application.put_env(:rekindle_build_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [web: [features: ["web"], wasm_opt: true]]
    )

    namespace = Path.join(root, "priv/static/rekindle")
    File.mkdir_p!(namespace)
    File.write!(Path.join(namespace, "entry.js.gz"), "stale-gz")
    File.write!(Path.join(namespace, "entry.js.br"), "stale-br")
    File.write!(Path.join(namespace, "keep.txt"), "keep")

    assert {:ok, selected} =
             Rekindle.build(:web,
               otp_app: :rekindle_build_test,
               project_root: root,
               profile: :release,
               cargo: tools.cargo,
               env: tools.env
             )

    refute File.exists?(Path.join(namespace, "entry.js.gz"))
    refute File.exists?(Path.join(namespace, "entry.js.br"))
    assert File.read!(Path.join(namespace, "keep.txt")) == "keep"

    entry_contents = File.read!(Path.join(namespace, "entry.js"))

    failing_wasm_opt = Path.join(root, "failing-wasm-opt")

    File.write!(
      failing_wasm_opt,
      """
      #!/bin/sh
      if [ "$1" = "--version" ]; then
        echo "wasm-opt version 134"
        exit 0
      fi
      echo "optimization failed" >&2
      exit 7
      """
    )

    File.chmod!(failing_wasm_opt, 0o755)

    assert {:error, %Rekindle.Web.Error{kind: :wasm_opt, output: output}} =
             Rekindle.build(:web,
               otp_app: :rekindle_build_test,
               project_root: root,
               profile: :release,
               cargo: tools.cargo,
               env: tools.env,
               wasm_opt: failing_wasm_opt
             )

    assert output =~ "optimization failed"
    assert File.read!(Path.join(namespace, "entry.js")) == entry_contents
    assert File.regular?(selected.artifact)
    assert Path.wildcard(Path.join(namespace, "web/.tmp-*")) == []
  end

  defp setup_web_wasm_opt_fixture(root, options \\ []) do
    workers = Keyword.get(options, :workers, [])
    File.mkdir_p!(Path.join(root, "crates/app/src/bin"))
    File.write!(Path.join(root, "crates/app/Cargo.toml"), "[package]\nname = \"fixture_ui\"\n")
    File.write!(Path.join(root, "crates/app/src/bin/web.rs"), "fn main() {}\n")

    env = %{
      "HOME" => Path.join(root, "home"),
      "XDG_CACHE_HOME" => Path.join(root, "cache")
    }

    cargo = Path.join(root, "fake-web-cargo")
    cargo_trace = Path.join(root, "cargo-trace")
    wasm_opt_trace = Path.join(root, "wasm-opt-trace")
    wasm_bindgen = Rekindle.Toolchain.wasm_bindgen_path("0.2.131", env)
    File.mkdir_p!(Path.dirname(wasm_bindgen))

    package_id = "fixture_ui 0.1.0"
    target_dir = Path.join(root, "crates/app/target/wasm32-unknown-unknown/release")

    targets =
      [
        %{
          "name" => "web",
          "kind" => ["bin"],
          "src_path" => Path.join(root, "crates/app/src/bin/web.rs")
        }
      ] ++
        Enum.map(workers, fn name ->
          %{
            "name" => "#{name}-worker",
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

    File.write!(
      cargo,
      """
      #!/bin/sh
      printf '%s\\n' "$*" >> '#{cargo_trace}'
      if [ "$1" = "metadata" ]; then
        printf '%s\\n' '#{metadata}'
        exit 0
      fi
      binary="web"
      while [ "$#" -gt 0 ]; do
        if [ "$1" = "--bin" ]; then
          binary="$2"
          break
        fi
        shift
      done
      mkdir -p '#{target_dir}'
      artifact="#{target_dir}/${binary}.wasm"
      printf 'wasm-%s' "$binary" > "$artifact"
      printf '{"reason":"compiler-artifact","package_id":"#{package_id}","target":{"name":"%s","kind":["bin"]},"filenames":["%s"],"executable":null}\\n' "$binary" "$artifact"
      """
    )

    File.chmod!(cargo, 0o755)

    File.write!(
      wasm_bindgen,
      """
      #!/bin/sh
      if [ "$1" = "--version" ]; then
        echo "wasm-bindgen 0.2.131"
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
      printf 'export default async function init() {}\\n' > "$output/${out_name}.js"
      printf 'raw-wasm-%s' "$out_name" > "$output/${out_name}_bg.wasm"
      """
    )

    File.chmod!(wasm_bindgen, 0o755)

    %{
      cargo: cargo,
      cargo_trace: cargo_trace,
      env: env,
      wasm_opt_trace: wasm_opt_trace
    }
  end

  defp install_fake_wasm_opt(tools, :ok) do
    path = Rekindle.Toolchain.wasm_opt_path("134", tools.env)
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      """
      #!/bin/sh
      if [ "$1" = "--version" ]; then
        echo "wasm-opt version 134"
        exit 0
      fi
      printf '%s\\n' "$*" >> '#{tools.wasm_opt_trace}'
      flag="$1"
      input=""
      output=""
      while [ "$#" -gt 0 ]; do
        if [ "$1" = "-o" ]; then
          output="$2"
          shift 2
          continue
        fi
        input="$1"
        shift
      done
      printf 'opt:%s:%s' "$flag" "$(cat "$input")" > "$output"
      """
    )

    File.chmod!(path, 0o755)
    path
  end

  defp fake_diagnostic_cargo(root, rendered) do
    diagnostic =
      Jason.encode!(%{
        "reason" => "compiler-message",
        "message" => %{
          "level" => "error",
          "message" => "oversized diagnostic",
          "rendered" => rendered,
          "spans" => []
        }
      })

    fake_output_cargo(root, diagnostic)
  end

  defp fake_output_cargo(root, output) do
    bin = Path.join(root, "fake-bin")
    path = Path.join(bin, "cargo")
    package_id = "fixture_ui 0.1.0"

    metadata =
      Jason.encode!(%{
        "packages" => [
          %{
            "id" => package_id,
            "name" => "fixture_ui",
            "manifest_path" => Path.join(root, "crates/app/Cargo.toml"),
            "targets" => [
              %{
                "name" => "desktop",
                "kind" => ["bin"],
                "src_path" => Path.join(root, "crates/app/src/bin/desktop.rs")
              }
            ],
            "dependencies" => [%{"name" => "gpui-kit"}]
          }
        ],
        "workspace_members" => [package_id],
        "workspace_root" => root,
        "target_directory" => Path.join(root, "crates/app/target")
      })

    File.mkdir_p!(bin)

    File.write!(
      path,
      """
      #!/bin/sh
      if [ "$1" = "metadata" ]; then
        printf '%s\\n' '#{metadata}'
        exit 0
      fi
      printf '%s\\n' '#{output}'
      exit 1
      """
    )

    File.chmod!(path, 0o755)
    bin
  end
end
