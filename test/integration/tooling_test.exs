defmodule Rekindle.ToolingTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Rekindle.{Doctor, Setup, Toolchain}

  setup do
    root = tmp_dir()
    File.mkdir_p!(Path.dirname(Path.join(root, "crates/app")))
    File.cp_r!("test/fixtures/cargo_project", Path.join(root, "crates/app"))
    generate_lockfile(root)

    previous = Application.get_env(:rekindle_tooling_test, Rekindle)

    Application.put_env(:rekindle_tooling_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [web: [], desktop: []]
    )

    on_exit(fn ->
      if previous do
        Application.put_env(:rekindle_tooling_test, Rekindle, previous)
      else
        Application.delete_env(:rekindle_tooling_test, Rekindle)
      end
    end)

    # The temporary HOME isolates Rekindle's caches. Rustup and Cargo keep
    # their own homes so that the real toolchain remains reachable.
    environment = %{
      "HOME" => Path.join(root, "home"),
      "XDG_CACHE_HOME" => Path.join(root, "cache"),
      "RUSTUP_HOME" => System.get_env("RUSTUP_HOME", Path.join(System.user_home!(), ".rustup")),
      "CARGO_HOME" => System.get_env("CARGO_HOME", Path.join(System.user_home!(), ".cargo"))
    }

    rustup = fake_rustup(root, [host_target!()])
    cargo = fake_cargo(root, :install)

    options = [
      project_root: root,
      cd: root,
      env: environment,
      cargo: cargo,
      rustup: rustup
    ]

    %{root: root, environment: environment, options: options}
  end

  test "setup installs missing enabled prerequisites and is idempotent", context do
    assert {:ok, first} = Setup.run(:rekindle_tooling_test, :enabled, context.options)
    assert changed?(first, :rust_web)
    assert changed?(first, :wasm_bindgen)

    assert {:ok, second} = Setup.run(:rekindle_tooling_test, :enabled, context.options)
    refute Enum.any?(second, &(&1.status == :changed))
    assert_trace_cwds(context.root, "rustup", context.root)
    assert_trace_cwds(context.root, "cargo", context.root)
    assert_trace_cwds(context.root, "wasm-bindgen", context.root)

    assert {:ok, path} =
             Toolchain.resolve_wasm_bindgen("0.2.131", env: context.environment, cd: context.root)

    assert path =~ "/cache/rekindle/tools/wasm-bindgen/0.2.131/"
  end

  test "desktop selection does not install Web tooling", context do
    assert {:ok, checks} = Setup.run(:rekindle_tooling_test, :desktop, context.options)
    refute Enum.any?(checks, &(&1.name == :wasm_bindgen))
    refute Enum.any?(checks, &(&1.name == :wasm_opt))

    refute File.exists?(Toolchain.wasm_bindgen_path("0.2.131", context.environment))
    refute File.exists?(Toolchain.wasm_opt_path("134", context.environment))
  end

  test "setup and doctor skip wasm-opt when disabled and manage it when enabled on web or worker",
       context do
    assert {:ok, setup_checks} = Setup.run(:rekindle_tooling_test, :web, context.options)
    refute Enum.any?(setup_checks, &(&1.name == :wasm_opt))

    assert {:ok, doctor_checks} = Doctor.run(:rekindle_tooling_test, context.options)
    refute Enum.any?(doctor_checks, &(&1.name == :wasm_opt))

    tarball =
      build_wasm_opt_tar_gz(context.root, "#!/bin/sh\necho 'wasm-opt version 134'\n")

    digest = :crypto.hash(:sha256, tarball) |> Base.encode16(case: :lower)

    wasm_opt_options =
      context.options ++
        [
          platform: "x86_64-linux",
          sha256: digest,
          downloader: fn _url -> {:ok, tarball} end
        ]

    Application.put_env(:rekindle_tooling_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [
        web: [
          wasm_opt: false,
          workers: [storage: [binary: "web", wasm_opt: true]]
        ]
      ]
    )

    assert {:error, missing_checks} = Doctor.run(:rekindle_tooling_test, context.options)
    assert error?(missing_checks, :wasm_opt)
    assert check!(missing_checks, :wasm_opt).message =~ "mix rekindle.setup web"

    assert {:ok, first_setup} = Setup.run(:rekindle_tooling_test, :web, wasm_opt_options)
    assert changed?(first_setup, :wasm_opt)

    assert {:ok, second_setup} = Setup.run(:rekindle_tooling_test, :web, wasm_opt_options)
    assert check!(second_setup, :wasm_opt).status == :ok

    assert {:ok, healthy_doctor} = Doctor.run(:rekindle_tooling_test, context.options)
    assert check!(healthy_doctor, :wasm_opt).status == :ok
  end

  defp build_wasm_opt_tar_gz(root, script) do
    tar_path =
      Path.join(root, "binaryen-#{System.unique_integer([:positive, :monotonic])}.tar.gz")

    :ok =
      :erl_tar.create(
        String.to_charlist(tar_path),
        [{~c"binaryen-version_134.a/bin/wasm-opt", script}],
        [:compressed]
      )

    File.read!(tar_path)
  end

  test "setup reports missing executables and failed installation", context do
    assert {:error, checks} =
             Setup.run(
               :rekindle_tooling_test,
               :enabled,
               Keyword.put(context.options, :cargo, Path.join(context.root, "missing-cargo"))
             )

    assert error?(checks, :cargo)

    failed_options =
      context.options
      |> Keyword.put(:cargo, fake_cargo(context.root, :fail_install))

    assert {:error, checks} = Setup.run(:rekindle_tooling_test, :web, failed_options)
    assert error?(checks, :wasm_bindgen)
  end

  test "setup rejects unusable Cargo executables", context do
    broken = Path.join(context.root, "broken-cargo")
    write_executable(broken, "#!/bin/sh\nexit 42\n")

    assert {:error, checks} =
             Setup.run(
               :rekindle_tooling_test,
               :desktop,
               Keyword.put(context.options, :cargo, broken)
             )

    assert error?(checks, :cargo)
    assert check!(checks, :cargo).message =~ "failed its readiness check"
  end

  test "Doctor checks a healthy project without mutating it", context do
    assert {:ok, _checks} = Setup.run(:rekindle_tooling_test, :enabled, context.options)
    clear_traces(context.root)
    before = snapshot(context.root)

    assert {:ok, checks} = Doctor.run(:rekindle_tooling_test, context.options)
    assert Enum.all?(checks, &(&1.status == :ok))
    assert Enum.any?(checks, &(&1.name == :web_plugin))
    assert Enum.any?(checks, &(&1.name == :desktop_binary))

    refute Enum.any?(
             checks,
             &String.match?(&1.message, ~r/browser|gpu adapter|graphics driver|runtime adapter/i)
           )

    assert snapshot(context.root) == before
    assert_trace_cwds(context.root, "rustup", context.root)
    assert_trace_cwds(context.root, "cargo", context.root)
    assert_trace_cwds(context.root, "wasm-bindgen", context.root)
  end

  test "Doctor reports Cargo readiness", context do
    real_cargo = System.find_executable("cargo")

    Application.put_env(:rekindle_tooling_test, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [desktop: []]
    )

    failing = Path.join(context.root, "doctor-failing-cargo")
    write_executable(failing, "#!/bin/sh\nexit 42\n")

    assert {:error, checks} =
             Doctor.run(:rekindle_tooling_test, Keyword.put(context.options, :cargo, failing))

    assert error?(checks, :cargo)

    valid = Path.join(context.root, "doctor-valid-cargo")

    write_executable(
      valid,
      """
      #!/bin/sh
      if [ "$1" = "--version" ]; then
        echo "cargo 1.88.0"
        exit 0
      fi
      exec "#{real_cargo}" "$@"
      """
    )

    assert {:ok, checks} =
             Doctor.run(:rekindle_tooling_test, Keyword.put(context.options, :cargo, valid))

    assert check!(checks, :cargo).message =~ "cargo 1.88.0"
  end

  test "Doctor reports malformed Cargo metadata without raising", context do
    cargo = Path.join(context.root, "malformed-metadata-cargo")

    write_executable(
      cargo,
      """
      #!/bin/sh
      if [ "$1" = "--version" ]; then
        echo "cargo 1.88.0"
        exit 0
      fi
      if [ "$1" = "metadata" ]; then
        echo '{"packages":[{}],"workspace_members":[],"target_directory":"target"}'
        exit 0
      fi
      exit 2
      """
    )

    assert {:error, checks} =
             Doctor.run(:rekindle_tooling_test, Keyword.put(context.options, :cargo, cargo))

    assert error?(checks, :cargo_metadata)
    assert check!(checks, :cargo_metadata).message =~ "invalid JSON"
  end

  test "Doctor reports malformed configuration and missing prerequisites", context do
    Application.put_env(:rekindle_tooling_test, Rekindle,
      plugin: :unknown,
      targets: [web: []]
    )

    assert {:error, [check]} = Doctor.run(:rekindle_tooling_test, context.options)
    assert check.name == :configuration
    assert check.status == :error
  end

  test "Doctor reports every missing prerequisite", context do
    missing_cargo =
      Keyword.put(context.options, :cargo, Path.join(context.root, "missing-cargo"))

    assert {:error, checks} = Doctor.run(:rekindle_tooling_test, missing_cargo)
    assert error?(checks, :cargo)
    assert error?(checks, :cargo_metadata)
    assert check!(checks, :cargo).message =~ "executable was not found"

    rustup = fake_rustup(context.root, [])
    options = Keyword.put(context.options, :rustup, rustup)

    assert {:error, checks} = Doctor.run(:rekindle_tooling_test, options)
    assert error?(checks, :rust_web)
    assert error?(checks, :rust_desktop)
    assert error?(checks, :wasm_bindgen)
    assert check!(checks, :rust_web).message =~ "mix rekindle.setup web"
    assert check!(checks, :wasm_bindgen).message =~ "mix rekindle.setup web"
  end

  test "setup rejects commands that succeed without installing their result", context do
    rustup = fake_rustup(context.root, [host_target!()], add?: false)
    options = Keyword.put(context.options, :rustup, rustup)

    assert {:error, checks} = Setup.run(:rekindle_tooling_test, :web, options)
    assert error?(checks, :rust_web)
    assert check!(checks, :rust_web).message =~ "still missing"

    cargo = fake_cargo(context.root, :no_install)

    rustup =
      fake_rustup(context.root, [
        "wasm32-unknown-unknown",
        host_target!()
      ])

    options =
      context.options
      |> Keyword.put(:cargo, cargo)
      |> Keyword.put(:rustup, rustup)

    assert {:error, checks} = Setup.run(:rekindle_tooling_test, :web, options)
    assert error?(checks, :wasm_bindgen)
    assert check!(checks, :wasm_bindgen).message =~ "version check failed"
  end

  test "Mix tasks report success and return nonzero on diagnosis failure", context do
    previous = Application.get_env(:rekindle, Rekindle)
    previous_path = System.get_env("PATH")
    previous_home = System.get_env("HOME")
    previous_cache = System.get_env("XDG_CACHE_HOME")
    previous_rustup_home = System.get_env("RUSTUP_HOME")
    previous_cargo_home = System.get_env("CARGO_HOME")
    real_cargo = System.find_executable("cargo")

    on_exit(fn ->
      restore_application_env(:rekindle, previous)
      restore_system_env("PATH", previous_path)
      restore_system_env("HOME", previous_home)
      restore_system_env("XDG_CACHE_HOME", previous_cache)
      restore_system_env("RUSTUP_HOME", previous_rustup_home)
      restore_system_env("CARGO_HOME", previous_cargo_home)
    end)

    Application.put_env(:rekindle, Rekindle,
      plugin: Rekindle.Plugin.GPUI,
      targets: [desktop: []]
    )

    System.put_env("PATH", context.root <> ":" <> (previous_path || ""))
    System.put_env("HOME", context.environment["HOME"])
    System.put_env("XDG_CACHE_HOME", context.environment["XDG_CACHE_HOME"])
    System.put_env("RUSTUP_HOME", context.environment["RUSTUP_HOME"])
    System.put_env("CARGO_HOME", context.environment["CARGO_HOME"])

    File.cd!(context.root, fn ->
      Mix.Task.reenable("rekindle.setup")
      assert capture_io(fn -> Mix.Tasks.Rekindle.Setup.run(["desktop"]) end) =~ "[ok]"

      Mix.Task.reenable("rekindle.doctor")
      assert capture_io(fn -> Mix.Tasks.Rekindle.Doctor.run([]) end) =~ "Cargo metadata is valid"

      write_executable(
        Path.join(context.root, "cargo"),
        """
        #!/bin/sh
        if [ "$1" = "--version" ]; then
          echo "not a Cargo version"
          exit 0
        fi
        exec "#{real_cargo}" "$@"
        """
      )

      Mix.Task.reenable("rekindle.doctor")

      assert_raise Mix.Error, "Rekindle Doctor found errors", fn ->
        capture_io(fn -> Mix.Tasks.Rekindle.Doctor.run([]) end)
      end

      Application.put_env(:rekindle, Rekindle,
        plugin: :invalid,
        targets: [desktop: []]
      )

      Mix.Task.reenable("rekindle.doctor")

      assert_raise Mix.Error, "Rekindle Doctor found errors", fn ->
        capture_io(fn -> Mix.Tasks.Rekindle.Doctor.run([]) end)
      end
    end)
  end

  defp changed?(checks, name),
    do: Enum.any?(checks, &(&1.name == name and &1.status == :changed))

  defp error?(checks, name),
    do: Enum.any?(checks, &(&1.name == name and &1.status == :error))

  defp check!(checks, name), do: Enum.find(checks, &(&1.name == name))

  defp generate_lockfile(root) do
    {_output, 0} =
      System.cmd(
        System.find_executable("cargo"),
        ["generate-lockfile", "--manifest-path", Path.join(root, "crates/app/Cargo.toml")],
        stderr_to_stdout: true
      )
  end

  defp fake_rustup(root, installed, options \\ []) do
    state = Path.join(root, "rust-targets")
    File.write!(state, Enum.join(installed, "\n") <> "\n")
    path = Path.join(root, "rustup")
    trace = prepare_trace(root, "rustup")
    add = if Keyword.get(options, :add?, true), do: "echo \"$3\" >> \"#{state}\"", else: ":"

    write_executable(
      path,
      """
      #!/bin/sh
      printf '%s\\n' "$PWD" >> "#{trace}"
      if [ "$1 $2 $3" = "target list --installed" ]; then
        cat "#{state}"
        exit 0
      fi
      if [ "$1 $2" = "target add" ]; then
        #{add}
        exit 0
      fi
      exit 2
      """
    )

    path
  end

  defp fake_cargo(root, install_result) do
    real_cargo = System.find_executable("cargo")
    path = Path.join(root, "cargo")
    cargo_trace = prepare_trace(root, "cargo")
    wasm_bindgen_trace = prepare_trace(root, "wasm-bindgen")

    install =
      case install_result do
        :install ->
          """
          while [ "$#" -gt 0 ]; do
            if [ "$1" = "--root" ]; then
              install_root="$2"
              break
            fi
            shift
          done
          mkdir -p "$install_root/bin"
          cat > "$install_root/bin/wasm-bindgen" <<'REKINDLE_TOOL'
          #!/bin/sh
          printf '%s\\n' "$PWD" >> "#{wasm_bindgen_trace}"
          echo "wasm-bindgen 0.2.131"
          REKINDLE_TOOL
          chmod +x "$install_root/bin/wasm-bindgen"
          exit 0
          """

        :fail_install ->
          "exit 17"

        :no_install ->
          "exit 0"
      end

    write_executable(
      path,
      """
      #!/bin/sh
      printf '%s\\n' "$PWD" >> "#{cargo_trace}"
      if [ "$1" = "install" ]; then
        #{install}
      fi
      exec "#{real_cargo}" "$@"
      """
    )

    path
  end

  defp snapshot(root) do
    root
    |> Path.join("**/*")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(fn path -> {Path.relative_to(path, root), File.read!(path)} end)
    |> Enum.sort()
  end

  defp clear_traces(root) do
    Enum.each(["rustup", "cargo", "wasm-bindgen"], &File.rm(trace_file(root, &1)))
  end

  defp assert_trace_cwds(root, name, expected) do
    paths =
      root
      |> trace_file(name)
      |> File.read!()
      |> String.split("\n", trim: true)

    assert paths != []
    assert Enum.all?(paths, &(&1 == expected))
  end

  defp prepare_trace(root, name) do
    path = trace_file(root, name)
    File.rm(path)
    on_exit(fn -> File.rm(path) end)
    path
  end

  defp trace_file(root, name),
    do: Path.join(System.tmp_dir!(), "#{Path.basename(root)}-#{name}-cwd")

  defp write_executable(path, contents) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
    File.chmod!(path, 0o755)
  end

  defp restore_application_env(app, nil), do: Application.delete_env(app, Rekindle)
  defp restore_application_env(app, value), do: Application.put_env(app, Rekindle, value)

  defp restore_system_env(name, nil), do: System.delete_env(name)
  defp restore_system_env(name, value), do: System.put_env(name, value)

  defp host_target! do
    {:ok, target} = Rekindle.Toolchain.host_target()
    target
  end

  defp tmp_dir do
    path =
      Path.join(
        System.tmp_dir!(),
        "rekindle-tooling-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(path)
    on_exit(fn -> File.rm_rf!(path) end)
    path
  end
end
