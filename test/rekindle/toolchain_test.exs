defmodule Rekindle.ToolchainTest do
  use ExUnit.Case, async: true

  alias Rekindle.Toolchain

  test "resolves Cargo through rustup in the client directory" do
    root = tmp_dir()
    client = Path.join(root, "crates/app")
    cargo = Path.join(root, "toolchains/nightly/bin/cargo")
    rustc = Path.join(root, "toolchains/nightly/bin/rustc")
    rustup = Path.join(root, "bin/rustup")
    trace = Path.join(root, "rustup-cwd")

    File.mkdir_p!(client)
    File.write!(Path.join(client, "rust-toolchain.toml"), "[toolchain]\nchannel = \"nightly\"\n")
    write_executable(cargo, "#!/bin/sh\necho 'cargo 1.99.0-nightly'\n")
    write_executable(rustc, "#!/bin/sh\necho 'rustc 1.99.0-nightly'\n")

    write_executable(
      rustup,
      """
      printf '%s' "$PWD" > "#{trace}"
      if [ "$1" = "which" ] && [ "$2" = "cargo" ]; then
        printf '%s\\n' "#{cargo}"
        exit 0
      fi
      if [ "$1" = "which" ] && [ "$2" = "rustc" ]; then
        printf '%s\\n' "#{rustc}"
        exit 0
      fi
      exit 1
      """
    )

    assert Toolchain.cargo_path(rustup: rustup, cd: client) == cargo
    assert File.read!(trace) == client
    assert {:ok, "1.99.0-nightly"} = Toolchain.cargo_version(rustup: rustup, cd: client)

    environment = Toolchain.cargo_environment(rustup: rustup, cd: client) |> Map.new()
    assert environment["RUSTC"] == rustc
    assert environment["PATH"] |> String.split(":") |> hd() == Path.dirname(cargo)
  end

  test "an explicit Cargo executable takes precedence over rustup" do
    root = tmp_dir()
    cargo = Path.join(root, "cargo")
    write_executable(cargo, "#!/bin/sh\necho 'cargo 1.90.0'\n")

    assert Toolchain.cargo_path(cargo: cargo, rustup: Path.join(root, "missing")) == cargo
  end

  test "does not fall back to a system Cargo when the project toolchain is unavailable" do
    root = tmp_dir()
    client = Path.join(root, "crates/app")
    rustup = Path.join(root, "bin/rustup")

    File.mkdir_p!(client)
    File.write!(Path.join(client, "rust-toolchain.toml"), "[toolchain]\nchannel = \"nightly\"\n")
    write_executable(rustup, "#!/bin/sh\nexit 1\n")

    expected = Path.join(Path.dirname(rustup), "cargo")
    assert Toolchain.cargo_path(rustup: rustup, cd: client) == expected

    assert {:error, %Toolchain.Error{kind: :missing_cargo}} =
             Toolchain.cargo_version(rustup: rustup, cd: client)
  end

  test "preserves an explicitly configured Rust compiler" do
    root = tmp_dir()
    rustc = Path.join(root, "rustc")
    write_executable(rustc, "#!/bin/sh\nexit 0\n")

    assert Toolchain.cargo_environment(rustc: rustc, env: [{"RUSTFLAGS", "-Dwarnings"}])
           |> Map.new() == %{"RUSTC" => rustc, "RUSTFLAGS" => "-Dwarnings"}

    assert Toolchain.cargo_environment(
             rustc: Path.join(root, "selected"),
             env: [{"RUSTC", rustc}]
           )
           |> Map.new() == %{"RUSTC" => Path.join(root, "selected")}
  end

  test "uses the rustc host target for desktop builds" do
    root = tmp_dir()
    x86 = fake_rustc(root, "x86_64-unknown-linux-gnu")
    arm = fake_rustc(root, "aarch64-unknown-linux-gnu")

    assert {:ok, "x86_64-unknown-linux-gnu"} = Toolchain.target(:desktop, rustc: x86)
    assert {:ok, "aarch64-unknown-linux-gnu"} = Toolchain.target(:desktop, rustc: arm)
  end

  test "resolves only the requested version in the user cache" do
    home = tmp_dir()
    environment = %{"XDG_CACHE_HOME" => Path.join(home, "cache"), "HOME" => home}

    first = install_fixture("0.2.125", environment)
    second = install_fixture("0.2.126", environment)

    assert {:ok, ^first} = Toolchain.resolve_wasm_bindgen("0.2.125", env: environment)
    assert {:ok, ^second} = Toolchain.resolve_wasm_bindgen("0.2.126", env: environment)
    assert first != second
  end

  test "does not search global executable directories" do
    home = tmp_dir()

    environment = %{
      "HOME" => home,
      "PATH" => Path.dirname(install_fixture("9.9.9", %{"HOME" => home}))
    }

    assert {:error, %Toolchain.Error{kind: :missing_wasm_bindgen}} =
             Toolchain.resolve_wasm_bindgen("0.2.126", env: environment)
  end

  test "rejects a mismatched cached executable" do
    environment = %{"HOME" => tmp_dir()}
    path = Toolchain.wasm_bindgen_path("0.2.126", environment)
    write_executable(path, "#!/bin/sh\necho 'wasm-bindgen 0.2.125'\n")

    assert {:error, %Toolchain.Error{kind: :version_mismatch}} =
             Toolchain.resolve_wasm_bindgen("0.2.126", env: environment)
  end

  test "installs through Cargo into the exact version root" do
    home = tmp_dir()
    environment = %{"XDG_CACHE_HOME" => Path.join(home, "cache"), "HOME" => home}
    cargo = fake_cargo(home, :success)

    assert {:ok, path} =
             Toolchain.install_wasm_bindgen("0.2.126",
               env: environment,
               cargo: cargo,
               cd: home
             )

    assert path == Toolchain.wasm_bindgen_path("0.2.126", environment)
    assert File.regular?(path)
    assert File.read!(Path.join(home, "cargo-arguments")) =~ "--version =0.2.126"

    assert File.read!(Path.join(home, "cargo-arguments")) =~
             "--root #{Path.dirname(Path.dirname(path))}"
  end

  test "reports installation failure without using another location" do
    home = tmp_dir()
    environment = %{"HOME" => home}

    assert {:error, %Toolchain.Error{kind: :install_failed}} =
             Toolchain.install_wasm_bindgen("0.2.126",
               env: environment,
               cargo: fake_cargo(home, :failure),
               cd: home
             )

    refute File.exists?(Toolchain.wasm_bindgen_path("0.2.126", environment))
  end

  test "resolves wasm-opt in the versioned cache or explicit override" do
    home = tmp_dir()
    environment = %{"XDG_CACHE_HOME" => Path.join(home, "cache"), "HOME" => home}
    cached = Toolchain.wasm_opt_path("134", environment)

    assert cached ==
             Path.join([home, "cache", "rekindle", "tools", "binaryen", "134", "bin", "wasm-opt"])

    assert {:error, %Toolchain.Error{kind: :missing_wasm_opt}} =
             Toolchain.resolve_wasm_opt("134", env: environment)

    write_executable(cached, "#!/bin/sh\necho 'wasm-opt version 134'\n")
    assert {:ok, ^cached} = Toolchain.resolve_wasm_opt("134", env: environment)

    override = Path.join(home, "custom-wasm-opt")
    write_executable(override, "#!/bin/sh\necho 'wasm-opt version 134 (custom)'\n")

    assert {:ok, ^override} =
             Toolchain.resolve_wasm_opt("134", env: environment, wasm_opt: override)
  end

  test "rejects mismatched or failing wasm-opt executables" do
    home = tmp_dir()
    environment = %{"HOME" => home}
    cached = Toolchain.wasm_opt_path("134", environment)

    write_executable(cached, "#!/bin/sh\necho 'wasm-opt version 133'\n")

    assert {:error, %Toolchain.Error{kind: :version_mismatch}} =
             Toolchain.resolve_wasm_opt("134", env: environment)

    write_executable(cached, "#!/bin/sh\necho 'wasm-opt version 1340'\n")

    assert {:error, %Toolchain.Error{kind: :version_mismatch}} =
             Toolchain.resolve_wasm_opt("134", env: environment)

    write_executable(cached, "#!/bin/sh\nexit 12\n")

    assert {:error, %Toolchain.Error{kind: :version_check_failed}} =
             Toolchain.resolve_wasm_opt("134", env: environment)
  end

  test "installs wasm-opt from a verified tarball and verifies the binary" do
    home = tmp_dir()
    environment = %{"XDG_CACHE_HOME" => Path.join(home, "cache"), "HOME" => home}

    tarball =
      build_tar_gz([
        {"binaryen-version_134.a/bin/wasm-opt", "#!/bin/sh\necho 'wasm-opt version 134'\n"},
        {"binaryen-version_134.a/lib/libbinaryen.so.1", "shared-lib-so"},
        {"binaryen-version_134.a/lib/libbinaryen.dylib", "shared-lib-dylib"},
        {"binaryen-version_134.a/lib/libbinaryen.a", "unused-static-archive"},
        {"binaryen-version_134.a/bin/wasm-as", "ignored-binary"}
      ])

    digest = sha256(tarball)
    test_pid = self()

    assert {:ok, path} =
             Toolchain.install_wasm_opt("134",
               env: environment,
               cd: home,
               platform: "x86_64-linux",
               sha256: digest,
               downloader: fn url ->
                 send(test_pid, {:downloaded, url})
                 {:ok, tarball}
               end
             )

    assert_received {:downloaded,
                     "https://github.com/WebAssembly/binaryen/releases/download/version_134.a/binaryen-version_134.a-x86_64-linux.tar.gz"}

    assert path == Toolchain.wasm_opt_path("134", environment)
    assert File.regular?(path)
    root = path |> Path.dirname() |> Path.dirname()
    so_path = Path.join(root, "lib/libbinaryen.so.1")
    dylib_path = Path.join(root, "lib/libbinaryen.dylib")
    assert File.read!(so_path) == "shared-lib-so"
    assert File.read!(dylib_path) == "shared-lib-dylib"
    assert Bitwise.band(File.stat!(so_path).mode, 0o777) == 0o755
    assert Bitwise.band(File.stat!(dylib_path).mode, 0o777) == 0o755
    refute File.exists?(Path.join(root, "lib/libbinaryen.a"))
    refute File.exists?(Path.join(root, "bin/wasm-as"))
    assert Path.wildcard(Path.join(root, ".tmp-binaryen-archive-*")) == []
  end

  test "streams wasm-opt downloads over HTTP, follows redirects, and enforces size caps" do
    home = tmp_dir()
    environment = %{"XDG_CACHE_HOME" => Path.join(home, "cache"), "HOME" => home}

    tarball =
      build_tar_gz([
        {"binaryen-version_134.a/bin/wasm-opt", "#!/bin/sh\necho 'wasm-opt version 134'\n"}
      ])

    digest = sha256(tarball)

    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)
    on_exit(fn -> :gen_tcp.close(listen) end)

    server =
      spawn_link(fn ->
        # 1) Redirect to /archive.tar.gz
        {:ok, s1} = :gen_tcp.accept(listen)
        {:ok, _req1} = :gen_tcp.recv(s1, 0)

        :gen_tcp.send(
          s1,
          "HTTP/1.1 302 Found\r\nLocation: /archive.tar.gz\r\nContent-Length: 0\r\n\r\n"
        )

        :gen_tcp.close(s1)

        # 2) Stream the valid tarball
        {:ok, s2} = :gen_tcp.accept(listen)
        {:ok, _req2} = :gen_tcp.recv(s2, 0)

        :gen_tcp.send(
          s2,
          "HTTP/1.1 200 OK\r\nContent-Length: #{byte_size(tarball)}\r\n\r\n" <> tarball
        )

        :gen_tcp.close(s2)

        # 3) Oversized response via Content-Length
        {:ok, s3} = :gen_tcp.accept(listen)
        {:ok, _req3} = :gen_tcp.recv(s3, 0)

        :gen_tcp.send(
          s3,
          "HTTP/1.1 200 OK\r\nContent-Length: 1024\r\n\r\n" <> :binary.copy("x", 64)
        )

        :gen_tcp.close(s3)

        # 4) Oversized chunked response without Content-Length
        {:ok, s4} = :gen_tcp.accept(listen)
        {:ok, _req4} = :gen_tcp.recv(s4, 0)

        :gen_tcp.send(
          s4,
          "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n40\r\n" <>
            :binary.copy("y", 64) <> "\r\n0\r\n\r\n"
        )

        :gen_tcp.close(s4)
      end)

    server_ref = Process.monitor(server)

    assert {:ok, path} =
             Toolchain.install_wasm_opt("134",
               env: environment,
               cd: home,
               platform: "x86_64-linux",
               sha256: digest,
               timeout: :infinity,
               download_url: "http://127.0.0.1:#{port}/redirect"
             )

    assert File.regular?(path)
    root = path |> Path.dirname() |> Path.dirname()
    assert Path.wildcard(Path.join(root, ".tmp-binaryen-archive-*")) == []

    oversize_env = %{"XDG_CACHE_HOME" => Path.join(home, "cache-oversize"), "HOME" => home}

    assert {:error, %Toolchain.Error{kind: :download_failed}} =
             Toolchain.install_wasm_opt("134",
               env: oversize_env,
               cd: home,
               platform: "x86_64-linux",
               sha256: digest,
               max_download_bytes: 32,
               download_url: "http://127.0.0.1:#{port}/too-big-header"
             )

    oversize_root =
      Toolchain.wasm_opt_path("134", oversize_env) |> Path.dirname() |> Path.dirname()

    assert Path.wildcard(Path.join(oversize_root, ".tmp-binaryen-archive-*")) == []

    assert {:error, %Toolchain.Error{kind: :download_failed}} =
             Toolchain.install_wasm_opt("134",
               env: oversize_env,
               cd: home,
               platform: "x86_64-linux",
               sha256: digest,
               max_download_bytes: 32,
               download_url: "http://127.0.0.1:#{port}/too-big-chunked"
             )

    assert Path.wildcard(Path.join(oversize_root, ".tmp-binaryen-archive-*")) == []
    refute File.exists?(Toolchain.wasm_opt_path("134", oversize_env))

    assert_receive {:DOWN, ^server_ref, :process, ^server, :normal}, 2_000
    refute_received {:http, _}
  end

  test "enforces case-insensitive HTTPS redirect protection" do
    assert {:error, %Toolchain.Error{kind: :download_failed}} =
             Toolchain.resolve_redirect_url(
               "HTTPS://github.com/WebAssembly/binaryen/releases/download/version_134.a/a.tar.gz",
               "http://example.com/a.tar.gz"
             )

    assert {:ok, "https://objects.githubusercontent.com/a.tar.gz"} =
             Toolchain.resolve_redirect_url(
               "HTTPS://github.com/WebAssembly/binaryen/releases/download/version_134.a/a.tar.gz",
               "HTTPS://objects.githubusercontent.com/a.tar.gz"
             )
  end

  test "detects Windows WOW64 host architecture via PROCESSOR_ARCHITEW6432 fallback" do
    assert {:ok, "x86_64-windows"} =
             Toolchain.detect_binaryen_platform(
               {:win32, :nt},
               "win32",
               %{"PROCESSOR_ARCHITECTURE" => "x86", "PROCESSOR_ARCHITEW6432" => "AMD64"}
             )

    assert {:ok, "arm64-windows"} =
             Toolchain.detect_binaryen_platform(
               {:win32, :nt},
               "win32",
               %{"PROCESSOR_ARCHITECTURE" => "x86", "PROCESSOR_ARCHITEW6432" => "ARM64"}
             )

    assert {:error, %Toolchain.Error{kind: :unsupported_platform}} =
             Toolchain.detect_binaryen_platform(
               {:win32, :nt},
               "win32",
               %{"PROCESSOR_ARCHITECTURE" => "x86"}
             )
  end

  test "rejects wasm-opt installation on checksum mismatch, unsafe archive, or unsupported platform" do
    home = tmp_dir()
    environment = %{"HOME" => home}

    tarball =
      build_tar_gz([
        {"binaryen-version_134.a/bin/wasm-opt", "#!/bin/sh\necho 'wasm-opt version 134'\n"}
      ])

    assert {:error, %Toolchain.Error{kind: :checksum_mismatch}} =
             Toolchain.install_wasm_opt("134",
               env: environment,
               cd: home,
               platform: "x86_64-linux",
               downloader: fn _url -> {:ok, tarball} end
             )

    refute File.exists?(Toolchain.wasm_opt_path("134", environment))

    assert {:error, %Toolchain.Error{kind: :unsupported_platform}} =
             Toolchain.install_wasm_opt("134",
               env: environment,
               cd: home,
               platform: "riscv64-linux",
               downloader: fn _url ->
                 flunk("downloader should not run for unsupported platform")
               end
             )

    traversal_tarball =
      build_tar_gz([
        {"../escape", "evil"},
        {"binaryen-version_134.a/bin/wasm-opt", "#!/bin/sh\necho 'wasm-opt version 134'\n"}
      ])

    assert {:error, %Toolchain.Error{kind: :invalid_archive}} =
             Toolchain.install_wasm_opt("134",
               env: environment,
               cd: home,
               platform: "x86_64-linux",
               sha256: sha256(traversal_tarball),
               downloader: fn _url -> {:ok, traversal_tarball} end
             )

    refute File.exists?(Toolchain.wasm_opt_path("134", environment))

    wrong_version_tarball =
      build_tar_gz([
        {"binaryen-version_134.a/bin/wasm-opt", "#!/bin/sh\necho 'wasm-opt version 133'\n"}
      ])

    assert {:error, %Toolchain.Error{kind: :version_mismatch}} =
             Toolchain.install_wasm_opt("134",
               env: environment,
               cd: home,
               platform: "x86_64-linux",
               sha256: sha256(wrong_version_tarball),
               downloader: fn _url -> {:ok, wrong_version_tarball} end
             )

    refute File.exists?(Toolchain.wasm_opt_path("134", environment))
  end

  defp build_tar_gz(entries) do
    tar_path =
      Path.join(
        System.tmp_dir!(),
        "rekindle-tar-#{System.unique_integer([:positive, :monotonic])}.tar.gz"
      )

    on_exit(fn -> File.rm(tar_path) end)

    tar_entries =
      Enum.map(entries, fn {name, content} ->
        {String.to_charlist(name), content}
      end)

    :ok = :erl_tar.create(String.to_charlist(tar_path), tar_entries, [:compressed])
    File.read!(tar_path)
  end

  defp sha256(bytes) do
    :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
  end

  defp install_fixture(version, environment) do
    path = Toolchain.wasm_bindgen_path(version, environment)
    write_executable(path, "#!/bin/sh\necho 'wasm-bindgen #{version}'\n")
    path
  end

  defp fake_cargo(root, result) do
    path = Path.join(root, "cargo")

    body =
      case result do
        :success ->
          """
          printf '%s' "$*" > "#{Path.join(root, "cargo-arguments")}"
          while [ "$#" -gt 0 ]; do
            if [ "$1" = "--root" ]; then
              install_root="$2"
              break
            fi
            shift
          done
          mkdir -p "$install_root/bin"
          printf '#!/bin/sh\\necho \"wasm-bindgen 0.2.126\"\\n' > "$install_root/bin/wasm-bindgen"
          chmod +x "$install_root/bin/wasm-bindgen"
          """

        :failure ->
          "exit 23"
      end

    write_executable(path, "#!/bin/sh\n#{body}")
    path
  end

  defp write_executable(path, contents) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
    File.chmod!(path, 0o755)
  end

  defp fake_rustc(root, target) do
    path = Path.join(root, "rustc-#{target}")
    write_executable(path, "#!/bin/sh\nprintf 'rustc 1.90.0\\nhost: #{target}\\n'\n")
    path
  end

  defp tmp_dir do
    path =
      Path.join(
        System.tmp_dir!(),
        "rekindle-toolchain-#{System.unique_integer([:positive, :monotonic])}"
      )

    File.mkdir_p!(path)
    on_exit(fn -> File.rm_rf!(path) end)
    path
  end
end
