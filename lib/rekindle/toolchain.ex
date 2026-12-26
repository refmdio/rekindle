defmodule Rekindle.Toolchain do
  @moduledoc false

  alias Rekindle.Publication
  alias Rekindle.Toolchain.{Error, Process}

  @wasm_bindgen_version "0.2.130"
  @wasm_opt_version "134"
  @binaryen_tag "version_134.a"
  @binaryen_release_base "https://github.com/WebAssembly/binaryen/releases/download/#{@binaryen_tag}"
  @max_download_bytes 256 * 1024 * 1024
  @binaryen_checksums %{
    "x86_64-linux" => "1d36402f83ccef82f7d53ed5cc4a1f55b73b4e9e141e469397cdcdc33d46f6dd",
    "aarch64-linux" => "9dee1c7735f4aaff2a18bd62b6087147f49dff66e709de436ffa7560a208c4df",
    "x86_64-macos" => "d79456af91d338282f04bce729445c84da569442b91fb1f0eab2c94175ed99ac",
    "arm64-macos" => "59b85a599916ea2956cf2cd83d7daf26911b3aa695c2102bb1daf39b818d732c",
    "x86_64-windows" => "ef0abc38c2ff255e767709ee8796597bfb728f3eb5715eed9041b6398ac7ed16",
    "arm64-windows" => "f623aa770cf721a94c1894ba1f856585551a3187425151ffbefd4faea9e0d5f1"
  }

  @spec wasm_bindgen_version() :: String.t()
  def wasm_bindgen_version, do: @wasm_bindgen_version

  @spec wasm_opt_version() :: String.t()
  def wasm_opt_version, do: @wasm_opt_version

  @spec cargo_path(keyword()) :: Path.t()
  def cargo_path(options \\ []) do
    Keyword.get(options, :cargo) ||
      rustup_tool_path("cargo", options) ||
      System.find_executable("cargo") ||
      "cargo"
  end

  @spec rustc_path(keyword()) :: Path.t()
  def rustc_path(options \\ []) do
    Keyword.get(options, :rustc) ||
      rustup_tool_path("rustc", options) ||
      System.find_executable("rustc") ||
      "rustc"
  end

  @spec cargo_environment(keyword(), atom()) :: [{String.t(), String.t()}]
  def cargo_environment(options, key \\ :env) do
    environment = options |> Keyword.get(key, []) |> Map.new()
    directory = Keyword.get(options, :cd, File.cwd!())

    environment =
      cond do
        rustc = Keyword.get(options, :rustc) ->
          Map.put(environment, "RUSTC", rustc)

        environment["RUSTC"] ->
          environment

        project_toolchain?(directory) ->
          Map.put(environment, "RUSTC", rustc_path(options))

        true ->
          environment
      end

    if project_toolchain?(directory) do
      path = environment["PATH"] || System.get_env("PATH", "")
      toolchain_bin = options |> cargo_path() |> Path.dirname()
      path = if path == "", do: toolchain_bin, else: toolchain_bin <> path_separator() <> path
      Map.put(environment, "PATH", path)
    else
      environment
    end
    |> Map.to_list()
  end

  @spec cargo_version(keyword()) :: {:ok, String.t()} | {:error, Error.t()}
  def cargo_version(options \\ []) do
    path = cargo_path(options)

    if Path.type(path) == :absolute and File.regular?(path) do
      check_cargo_version(path, options)
    else
      error(:missing_cargo, "cargo executable was not found")
    end
  end

  @spec rustup_path(keyword()) :: Path.t()
  def rustup_path(options \\ []) do
    Keyword.get(options, :rustup) || System.find_executable("rustup") || "rustup"
  end

  @spec host_target(keyword()) :: {:ok, String.t()} | {:error, Error.t()}
  def host_target(options \\ []) do
    rustc = rustc_path(options)

    case Process.run(rustc, ["-vV"],
           cd: Keyword.get(options, :cd, File.cwd!()),
           timeout: Keyword.get(options, :timeout, 30_000),
           output_limit: 16_000
         ) do
      {:ok, %{status: 0, output: output}} ->
        case Regex.run(~r/^host:\s+(\S+)$/m, output) do
          [_, target] -> {:ok, target}
          _ -> error(:invalid_rustc, "rustc did not report its host target")
        end

      {:ok, result} ->
        error(:invalid_rustc, "rustc host detection failed", output: result.output)

      {:error, reason} ->
        process_error(:invalid_rustc, "rustc host detection", reason)
    end
  end

  @spec target(:web | :desktop, keyword()) :: {:ok, String.t()} | {:error, Error.t()}
  def target(name, options \\ [])
  def target(:web, _options), do: {:ok, "wasm32-unknown-unknown"}

  def target(:desktop, options), do: host_target(options)

  @spec installed_rust_targets(keyword()) :: {:ok, [String.t()]} | {:error, Error.t()}
  def installed_rust_targets(options \\ []) do
    case Process.run(rustup_path(options), ["target", "list", "--installed"],
           cd: Keyword.get(options, :cd, File.cwd!()),
           timeout: Keyword.get(options, :timeout, 30_000),
           output_limit: 64_000,
           env: Keyword.get(options, :process_env, [])
         ) do
      {:ok, %{status: 0, output: output}} ->
        {:ok, String.split(output, ~r/\s+/, trim: true)}

      {:ok, result} ->
        error(:rustup_failed, "rustup target list failed", output: result.output)

      {:error, reason} ->
        process_error(:rustup_failed, "rustup target list", reason)
    end
  end

  @spec install_rust_target(String.t(), keyword()) :: :ok | {:error, Error.t()}
  def install_rust_target(target, options \\ []) do
    case Process.run(rustup_path(options), ["target", "add", target],
           cd: Keyword.get(options, :cd, File.cwd!()),
           timeout: Keyword.get(options, :timeout, 600_000),
           output_limit: 8_000_000,
           env: Keyword.get(options, :process_env, [])
         ) do
      {:ok, %{status: 0}} ->
        :ok

      {:ok, result} ->
        error(:rust_target_install_failed, "rustup target add #{target} failed",
          output: result.output
        )

      {:error, reason} ->
        process_error(:rust_target_install_failed, "rustup target add #{target}", reason)
    end
  end

  @spec wasm_bindgen_path(String.t(), map()) :: Path.t()
  def wasm_bindgen_path(version \\ @wasm_bindgen_version, environment \\ System.get_env()) do
    Path.join([
      cache_home(environment),
      "rekindle",
      "tools",
      "wasm-bindgen",
      version,
      "bin",
      "wasm-bindgen"
    ])
  end

  @spec resolve_wasm_bindgen(String.t(), keyword()) ::
          {:ok, Path.t()} | {:error, Error.t()}
  def resolve_wasm_bindgen(version \\ @wasm_bindgen_version, options \\ []) do
    path = wasm_bindgen_path(version, Keyword.get(options, :env, System.get_env()))

    if File.regular?(path) do
      verify_wasm_bindgen(path, version, options)
    else
      error(:missing_wasm_bindgen, "wasm-bindgen #{version} is not installed at #{path}")
    end
  end

  @spec install_wasm_bindgen(String.t(), keyword()) ::
          {:ok, Path.t()} | {:error, Error.t()}
  def install_wasm_bindgen(version \\ @wasm_bindgen_version, options \\ []) do
    environment = Keyword.get(options, :env, System.get_env())
    path = wasm_bindgen_path(version, environment)
    root = path |> Path.dirname() |> Path.dirname()
    cargo = cargo_path(options)

    arguments = [
      "install",
      "wasm-bindgen-cli",
      "--version",
      "=#{version}",
      "--locked",
      "--root",
      root
    ]

    with :ok <- File.mkdir_p(root),
         {:ok, %{status: 0}} <-
           Process.run(cargo, arguments,
             cd: Keyword.get(options, :cd, File.cwd!()),
             timeout: Keyword.get(options, :timeout, 600_000),
             output_limit: 8_000_000,
             env: cargo_environment(options, :process_env)
           ) do
      verify_wasm_bindgen(path, version, options)
    else
      {:ok, result} ->
        error(
          :install_failed,
          "cargo install wasm-bindgen-cli #{version} failed with status #{result.status}",
          output: result.output
        )

      {:error, :timeout} ->
        process_error(:install_failed, "cargo install wasm-bindgen-cli #{version}", :timeout)

      {:error, :output_limit} ->
        process_error(
          :install_failed,
          "cargo install wasm-bindgen-cli #{version}",
          :output_limit
        )

      {:error, {:start, _reason} = reason} ->
        process_error(:install_failed, "cargo install wasm-bindgen-cli #{version}", reason)

      {:error, {:invalid_option, _option} = reason} ->
        process_error(:install_failed, "cargo install wasm-bindgen-cli #{version}", reason)

      {:error, reason} ->
        error(
          :cache_unavailable,
          "could not create the wasm-bindgen cache root: #{:file.format_error(reason)}"
        )
    end
  end

  defp verify_wasm_bindgen(path, version, options) do
    case Process.run(path, ["--version"],
           cd: Keyword.get(options, :cd, File.cwd!()),
           timeout: Keyword.get(options, :timeout, 10_000),
           output_limit: 4_096
         ) do
      {:ok, %{status: 0, output: output}} ->
        case String.trim(output) do
          "wasm-bindgen " <> ^version -> {:ok, path}
          actual -> error(:version_mismatch, "expected wasm-bindgen #{version}, got: #{actual}")
        end

      {:ok, result} ->
        error(:version_check_failed, "wasm-bindgen version check failed", output: result.output)

      {:error, reason} ->
        process_error(:version_check_failed, "wasm-bindgen version check", reason)
    end
  end

  @spec wasm_opt_path(String.t(), map()) :: Path.t()
  def wasm_opt_path(version \\ @wasm_opt_version, environment \\ System.get_env()) do
    Path.join([
      cache_home(environment),
      "rekindle",
      "tools",
      "binaryen",
      version,
      "bin",
      wasm_opt_executable_name()
    ])
  end

  @spec resolve_wasm_opt(String.t(), keyword()) :: {:ok, Path.t()} | {:error, Error.t()}
  def resolve_wasm_opt(version \\ @wasm_opt_version, options \\ []) do
    path =
      Keyword.get(options, :wasm_opt) ||
        wasm_opt_path(version, Keyword.get(options, :env, System.get_env()))

    if File.regular?(path) do
      verify_wasm_opt(path, version, options)
    else
      error(:missing_wasm_opt, "wasm-opt #{version} is not installed at #{path}")
    end
  end

  @spec install_wasm_opt(String.t(), keyword()) :: {:ok, Path.t()} | {:error, Error.t()}
  def install_wasm_opt(version \\ @wasm_opt_version, options \\ []) do
    environment = Keyword.get(options, :env, System.get_env())
    path = wasm_opt_path(version, environment)
    root = path |> Path.dirname() |> Path.dirname()

    with {:ok, platform} <- resolve_binaryen_platform(options, environment),
         {:ok, expected_sha256} <- binaryen_checksum(version, platform, options),
         url = binaryen_download_url(platform, options),
         :ok <- ensure_cache_directory(root),
         {:ok, archive_path} <- create_temp_archive(root) do
      try do
        with :ok <- download_binaryen_to_file(url, archive_path, options),
             :ok <- verify_file_checksum(archive_path, expected_sha256),
             {:ok, files} <- extract_wasm_opt_from_file(archive_path, platform),
             :ok <- write_binaryen_files(root, path, files) do
          case verify_wasm_opt(path, version, options) do
            {:ok, verified} ->
              {:ok, verified}

            {:error, error} ->
              File.rm(path)
              {:error, error}
          end
        end
      after
        File.rm(archive_path)
      end
    end
  end

  defp ensure_cache_directory(root) do
    case File.mkdir_p(root) do
      :ok ->
        :ok

      {:error, reason} ->
        error(
          :cache_unavailable,
          "could not create the wasm-opt cache directory: #{:file.format_error(reason)}"
        )
    end
  end

  defp create_temp_archive(root) do
    case Publication.temporary_file(root, ".tmp-binaryen-archive-") do
      {:ok, archive_path} ->
        {:ok, archive_path}

      {:error, reason} ->
        error(
          :cache_unavailable,
          "could not create temporary wasm-opt archive: #{:file.format_error(reason)}"
        )
    end
  end

  defp verify_wasm_opt(path, version, options) do
    case Process.run(path, ["--version"],
           cd: Keyword.get(options, :cd, File.cwd!()),
           timeout: Keyword.get(options, :timeout, 10_000),
           output_limit: 4_096
         ) do
      {:ok, %{status: 0, output: output}} ->
        trimmed = String.trim(output)

        if wasm_opt_version_match?(trimmed, version) do
          {:ok, path}
        else
          error(:version_mismatch, "expected wasm-opt #{version}, got: #{trimmed}")
        end

      {:ok, result} ->
        error(:version_check_failed, "wasm-opt version check failed", output: result.output)

      {:error, reason} ->
        process_error(:version_check_failed, "wasm-opt version check", reason)
    end
  end

  defp wasm_opt_version_match?(output, version) do
    prefix = "wasm-opt version #{version}"

    output == prefix or
      String.starts_with?(output, prefix <> " ") or
      String.starts_with?(output, prefix <> "\n") or
      String.starts_with?(output, prefix <> "\r")
  end

  defp wasm_opt_executable_name do
    case :os.type() do
      {:win32, _name} -> "wasm-opt.exe"
      _type -> "wasm-opt"
    end
  end

  defp resolve_binaryen_platform(options, environment) do
    case Keyword.fetch(options, :platform) do
      {:ok, platform} when is_binary(platform) ->
        if Map.has_key?(@binaryen_checksums, platform) do
          {:ok, platform}
        else
          error(:unsupported_platform, "wasm-opt is not available for platform #{platform}")
        end

      {:ok, other} ->
        error(:unsupported_platform, "wasm-opt is not available for platform #{inspect(other)}")

      :error ->
        arch = :erlang.system_info(:system_architecture) |> to_string()
        detect_binaryen_platform(:os.type(), arch, environment)
    end
  end

  @doc false
  @spec detect_binaryen_platform(tuple(), String.t(), map()) ::
          {:ok, String.t()} | {:error, Error.t()}
  def detect_binaryen_platform(os_type, arch, environment \\ System.get_env()) do
    arch = String.downcase(arch)

    with {:ok, os} <- detect_binaryen_os(os_type),
         {:ok, cpu} <- detect_binaryen_cpu(os, arch, environment),
         {:ok, platform} <- binaryen_platform_name(os, cpu) do
      {:ok, platform}
    else
      :error ->
        error(
          :unsupported_platform,
          "wasm-opt is not available for this platform (#{inspect(os_type)}, #{arch})"
        )
    end
  end

  defp detect_binaryen_os({:unix, :linux}), do: {:ok, :linux}
  defp detect_binaryen_os({:unix, :darwin}), do: {:ok, :macos}
  defp detect_binaryen_os({:win32, _name}), do: {:ok, :windows}
  defp detect_binaryen_os(_other), do: :error

  defp detect_binaryen_cpu(_os, arch, environment) do
    cond do
      String.starts_with?(arch, ["x86_64", "amd64"]) ->
        {:ok, :x86_64}

      String.starts_with?(arch, ["aarch64", "arm64"]) ->
        {:ok, :arm64}

      arch == "win32" ->
        detect_windows_cpu(environment)

      true ->
        :error
    end
  end

  defp detect_windows_cpu(environment) do
    parse_windows_arch(Map.get(environment, "PROCESSOR_ARCHITECTURE", "")) ||
      parse_windows_arch(Map.get(environment, "PROCESSOR_ARCHITEW6432", "")) ||
      :error
  end

  defp parse_windows_arch(value) when is_binary(value) do
    case String.upcase(value) do
      "AMD64" -> {:ok, :x86_64}
      "ARM64" -> {:ok, :arm64}
      _ -> nil
    end
  end

  defp parse_windows_arch(_value), do: nil

  defp binaryen_platform_name(:linux, :x86_64), do: {:ok, "x86_64-linux"}
  defp binaryen_platform_name(:linux, :arm64), do: {:ok, "aarch64-linux"}
  defp binaryen_platform_name(:macos, :x86_64), do: {:ok, "x86_64-macos"}
  defp binaryen_platform_name(:macos, :arm64), do: {:ok, "arm64-macos"}
  defp binaryen_platform_name(:windows, :x86_64), do: {:ok, "x86_64-windows"}
  defp binaryen_platform_name(:windows, :arm64), do: {:ok, "arm64-windows"}
  defp binaryen_platform_name(_os, _cpu), do: :error

  defp binaryen_checksum(version, platform, options) do
    case Keyword.fetch(options, :sha256) do
      {:ok, sha256} when is_binary(sha256) ->
        {:ok, String.downcase(sha256)}

      _ ->
        if version == @wasm_opt_version do
          {:ok, Map.fetch!(@binaryen_checksums, platform)}
        else
          error(
            :unsupported_version,
            "no pinned Binaryen checksum for wasm-opt #{version}"
          )
        end
    end
  end

  defp binaryen_download_url(platform, options) do
    Keyword.get(options, :download_url) ||
      "#{@binaryen_release_base}/binaryen-#{@binaryen_tag}-#{platform}.tar.gz"
  end

  defp download_binaryen_to_file(url, destination, options) do
    max_bytes = Keyword.get(options, :max_download_bytes, @max_download_bytes)

    case Keyword.get(options, :downloader) do
      downloader when is_function(downloader, 1) ->
        case downloader.(url) do
          {:ok, bytes} when is_binary(bytes) ->
            write_downloaded_bytes(url, destination, bytes, max_bytes)

          {:error, %Error{} = error} ->
            {:error, error}

          {:error, reason} ->
            error(:download_failed, "failed to download #{url}: #{inspect(reason)}")
        end

      nil ->
        timeout = Keyword.get(options, :timeout, 120_000)

        Task.async(fn ->
          http_get_to_file(url, destination, timeout, max_bytes, 5)
        end)
        |> Task.await(:infinity)
    end
  end

  defp write_downloaded_bytes(url, destination, bytes, max_bytes) do
    if byte_size(bytes) > max_bytes do
      error(
        :download_failed,
        "download from #{url} exceeded the maximum size of #{max_bytes} bytes"
      )
    else
      case File.write(destination, bytes) do
        :ok ->
          :ok

        {:error, reason} ->
          error(
            :cache_unavailable,
            "could not write #{destination}: #{:file.format_error(reason)}"
          )
      end
    end
  end

  defp http_get_to_file(url, destination, timeout, max_bytes, max_redirects) do
    with {:ok, _apps} <- ensure_http_started() do
      connect_timeout = if(timeout == :infinity, do: 30_000, else: min(timeout, 30_000))

      http_options =
        [
          timeout: timeout,
          connect_timeout: connect_timeout,
          autoredirect: false
        ] ++ if(https_url?(url), do: [ssl: ssl_options()], else: [])

      request = {String.to_charlist(url), [{~c"user-agent", ~c"rekindle"}]}
      deadline = compute_deadline(timeout)

      case :httpc.request(:get, request, http_options, stream: {:self, :once}, sync: false) do
        {:ok, request_id} ->
          receive_http_response(
            request_id,
            url,
            destination,
            timeout,
            deadline,
            max_bytes,
            max_redirects
          )

        {:error, reason} ->
          error(:download_failed, "failed to download #{url}: #{inspect(reason)}")
      end
    end
  end

  defp receive_http_response(
         request_id,
         url,
         destination,
         timeout,
         deadline,
         max_bytes,
         max_redirects
       ) do
    remaining = remaining_ms(deadline)

    receive do
      {:http, {^request_id, :stream_start, headers, pid}} ->
        handle_http_stream_start(
          request_id,
          pid,
          headers,
          url,
          destination,
          deadline,
          max_bytes
        )

      {:http, {^request_id, {{_version, 200, _reason}, _headers, body}}} ->
        write_downloaded_bytes(url, destination, body, max_bytes)

      {:http, {^request_id, {{_version, status, _reason}, headers, _body}}}
      when status in [301, 302, 303, 307, 308] and max_redirects > 0 ->
        follow_redirect(url, destination, headers, timeout, max_bytes, max_redirects - 1)

      {:http, {^request_id, {{_version, status, _reason}, _headers, _body}}} ->
        error(:download_failed, "failed to download #{url}: HTTP #{status}")

      {:http, {^request_id, {:error, reason}}} ->
        error(:download_failed, "failed to download #{url}: #{inspect(reason)}")
    after
      remaining ->
        cancel_http_request(request_id)
        error(:download_failed, "download from #{url} timed out")
    end
  end

  defp handle_http_stream_start(
         request_id,
         pid,
         headers,
         url,
         destination,
         deadline,
         max_bytes
       ) do
    case content_length_header(headers) do
      {:ok, length} when length > max_bytes ->
        cancel_http_request(request_id)

        error(
          :download_failed,
          "download from #{url} exceeded the maximum size of #{max_bytes} bytes"
        )

      _ ->
        case File.open(destination, [:write, :binary, :raw]) do
          {:ok, io} ->
            try do
              :ok = :httpc.stream_next(pid)
              receive_http_chunks(request_id, pid, io, url, deadline, 0, max_bytes)
            after
              File.close(io)
            end

          {:error, reason} ->
            cancel_http_request(request_id)

            error(
              :cache_unavailable,
              "could not open #{destination}: #{:file.format_error(reason)}"
            )
        end
    end
  end

  defp receive_http_chunks(request_id, pid, io, url, deadline, received, max_bytes) do
    remaining = remaining_ms(deadline)

    receive do
      {:http, {^request_id, :stream, chunk}} ->
        next_received = received + byte_size(chunk)

        if next_received > max_bytes do
          cancel_http_request(request_id)

          error(
            :download_failed,
            "download from #{url} exceeded the maximum size of #{max_bytes} bytes"
          )
        else
          case :file.write(io, chunk) do
            :ok ->
              :ok = :httpc.stream_next(pid)
              receive_http_chunks(request_id, pid, io, url, deadline, next_received, max_bytes)

            {:error, reason} ->
              cancel_http_request(request_id)

              error(
                :cache_unavailable,
                "could not write downloaded archive: #{:file.format_error(reason)}"
              )
          end
        end

      {:http, {^request_id, :stream_end, _headers}} ->
        :ok

      {:http, {^request_id, {:error, reason}}} ->
        error(:download_failed, "failed to download #{url}: #{inspect(reason)}")
    after
      remaining ->
        cancel_http_request(request_id)
        error(:download_failed, "download from #{url} timed out")
    end
  end

  defp cancel_http_request(request_id) do
    _ = :httpc.cancel_request(request_id)
    drain_http_messages(request_id)
  end

  defp drain_http_messages(request_id) do
    receive do
      {:http, tuple} when is_tuple(tuple) and elem(tuple, 0) == request_id ->
        drain_http_messages(request_id)
    after
      0 -> :ok
    end
  end

  defp compute_deadline(:infinity), do: :infinity
  defp compute_deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp remaining_ms(:infinity), do: :infinity

  defp remaining_ms(deadline) do
    max(deadline - System.monotonic_time(:millisecond), 0)
  end

  defp content_length_header(headers) do
    case find_header(headers, "content-length") do
      nil ->
        :error

      value ->
        case Integer.parse(String.trim(value)) do
          {length, ""} when length >= 0 -> {:ok, length}
          _ -> :error
        end
    end
  end

  defp ensure_http_started do
    with :ok <- ensure_mix_applications([:inets, :public_key, :ssl]),
         {:ok, _} <- Application.ensure_all_started(:inets),
         {:ok, _} <- Application.ensure_all_started(:public_key),
         {:ok, _} <- Application.ensure_all_started(:ssl) do
      {:ok, :started}
    else
      {:error, reason} ->
        error(:download_failed, "could not start HTTP client applications: #{inspect(reason)}")
    end
  end

  defp ensure_mix_applications(apps) do
    if Code.ensure_loaded?(Mix) and function_exported?(Mix, :ensure_application!, 1) do
      try do
        Enum.each(apps, &Mix.ensure_application!/1)
        :ok
      rescue
        error -> {:error, error}
      end
    else
      :ok
    end
  end

  defp follow_redirect(current_url, destination, headers, timeout, max_bytes, remaining_redirects) do
    case find_header(headers, "location") do
      nil ->
        error(:download_failed, "redirect from #{current_url} did not include a Location header")

      location ->
        case resolve_redirect_url(current_url, location) do
          {:ok, next_url} ->
            http_get_to_file(next_url, destination, timeout, max_bytes, remaining_redirects)

          {:error, error} ->
            {:error, error}
        end
    end
  end

  @doc false
  @spec resolve_redirect_url(String.t(), String.t()) :: {:ok, String.t()} | {:error, Error.t()}
  def resolve_redirect_url(current_url, location) do
    next_uri = URI.merge(URI.parse(current_url), URI.parse(location))
    next_url = URI.to_string(next_uri)

    if https_url?(current_url) and next_uri.scheme != "https" do
      error(
        :download_failed,
        "refusing insecure redirect from #{current_url} to #{next_url}"
      )
    else
      {:ok, next_url}
    end
  end

  defp https_url?(url), do: URI.parse(url).scheme == "https"

  defp find_header(headers, name) do
    Enum.find_value(headers, fn {key, value} ->
      if key |> to_string() |> String.downcase() == name do
        to_string(value)
      end
    end)
  end

  defp ssl_options do
    cacerts =
      try do
        :public_key.cacerts_get()
      rescue
        _ -> []
      end

    base = [
      verify: :verify_peer,
      depth: 3,
      customize_hostname_check: [
        match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
      ]
    ]

    if cacerts != [], do: Keyword.put(base, :cacerts, cacerts), else: base
  end

  defp verify_file_checksum(archive_path, expected_sha256) do
    actual =
      archive_path
      |> File.stream!(65_536, [])
      |> Enum.reduce(:crypto.hash_init(:sha256), fn chunk, acc ->
        :crypto.hash_update(acc, chunk)
      end)
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)

    if actual == expected_sha256 do
      :ok
    else
      error(
        :checksum_mismatch,
        "wasm-opt archive SHA-256 mismatch: expected #{expected_sha256}, got #{actual}"
      )
    end
  end

  defp extract_wasm_opt_from_file(archive_path, platform) do
    executable = if String.ends_with?(platform, "-windows"), do: "wasm-opt.exe", else: "wasm-opt"
    tar_path = String.to_charlist(archive_path)

    with {:ok, table_entries} <- read_tar_table(tar_path),
         {:ok, selected_files} <- select_binaryen_entries(table_entries, executable),
         {:ok, extracted} <- extract_selected_entries(tar_path, selected_files) do
      collect_binaryen_files(extracted, executable)
    end
  end

  defp read_tar_table(tar_path) do
    case :erl_tar.table(tar_path, [:compressed]) do
      {:ok, entries} ->
        {:ok, entries}

      {:error, reason} ->
        error(:invalid_archive, "could not read wasm-opt archive: #{inspect(reason)}")
    end
  end

  defp select_binaryen_entries(entries, executable) do
    entries
    |> Enum.reduce_while({:ok, %{main: nil, selected: []}}, fn name, {:ok, acc} ->
      entry_path = List.to_string(name)

      case safe_archive_segments(entry_path) do
        {:ok, segments} ->
          {:cont, {:ok, select_binaryen_entry(acc, name, segments, executable)}}

        {:error, :unsafe_path} ->
          {:halt,
           error(:invalid_archive, "wasm-opt archive contains an unsafe path: #{entry_path}")}
      end
    end)
    |> case do
      {:ok, %{main: nil}} ->
        error(:invalid_archive, "wasm-opt archive does not contain bin/#{executable}")

      {:ok, %{selected: selected}} ->
        {:ok, Enum.reverse(selected)}

      {:error, error} ->
        {:error, error}
    end
  end

  defp select_binaryen_entry(acc, name, ["bin", executable], executable),
    do: %{acc | main: name, selected: [name | acc.selected]}

  defp select_binaryen_entry(acc, name, [_top, "bin", executable], executable),
    do: %{acc | main: name, selected: [name | acc.selected]}

  defp select_binaryen_entry(acc, name, ["lib", lib_name], _executable) do
    if runtime_shared_library?(lib_name),
      do: %{acc | selected: [name | acc.selected]},
      else: acc
  end

  defp select_binaryen_entry(acc, name, [_top, "lib", lib_name], _executable) do
    if runtime_shared_library?(lib_name),
      do: %{acc | selected: [name | acc.selected]},
      else: acc
  end

  defp select_binaryen_entry(acc, name, ["bin", "binaryen.dll"], _executable),
    do: %{acc | selected: [name | acc.selected]}

  defp select_binaryen_entry(acc, name, [_top, "bin", "binaryen.dll"], _executable),
    do: %{acc | selected: [name | acc.selected]}

  defp select_binaryen_entry(acc, _name, _segments, _executable), do: acc

  defp extract_selected_entries(tar_path, selected_files) do
    case :erl_tar.extract(tar_path, [:compressed, :memory, {:files, selected_files}]) do
      {:ok, entries} ->
        {:ok, entries}

      {:error, reason} ->
        error(:invalid_archive, "could not extract wasm-opt archive: #{inspect(reason)}")
    end
  end

  defp collect_binaryen_files(entries, executable) do
    entries
    |> Enum.reduce_while({:ok, %{main: nil, companions: []}}, fn {name, content}, {:ok, acc} ->
      entry_path = List.to_string(name)

      case safe_archive_segments(entry_path) do
        {:ok, segments} ->
          {:cont, {:ok, classify_binaryen_entry(acc, segments, executable, content)}}

        {:error, :unsafe_path} ->
          {:halt,
           error(:invalid_archive, "wasm-opt archive contains an unsafe path: #{entry_path}")}
      end
    end)
    |> case do
      {:ok, %{main: nil}} ->
        error(:invalid_archive, "wasm-opt archive does not contain bin/#{executable}")

      {:ok, %{main: main, companions: companions}} ->
        {:ok, %{main: main, companions: Enum.reverse(companions)}}

      {:error, error} ->
        {:error, error}
    end
  end

  defp safe_archive_segments(path) do
    if String.starts_with?(path, "/") or String.contains?(path, "\\") do
      {:error, :unsafe_path}
    else
      segments = String.split(path, "/")

      if ".." in segments do
        {:error, :unsafe_path}
      else
        {:ok, Enum.reject(segments, &(&1 in ["", "."]))}
      end
    end
  end

  defp classify_binaryen_entry(acc, ["bin", executable], executable, content),
    do: %{acc | main: content}

  defp classify_binaryen_entry(acc, [_top, "bin", executable], executable, content),
    do: %{acc | main: content}

  defp classify_binaryen_entry(acc, ["lib", name], _executable, content) do
    maybe_add_companion(acc, :lib, name, content)
  end

  defp classify_binaryen_entry(acc, [_top, "lib", name], _executable, content) do
    maybe_add_companion(acc, :lib, name, content)
  end

  defp classify_binaryen_entry(acc, ["bin", "binaryen.dll"], _executable, content) do
    %{acc | companions: [{:bin, "binaryen.dll", content} | acc.companions]}
  end

  defp classify_binaryen_entry(acc, [_top, "bin", "binaryen.dll"], _executable, content) do
    %{acc | companions: [{:bin, "binaryen.dll", content} | acc.companions]}
  end

  defp classify_binaryen_entry(acc, _segments, _executable, _content), do: acc

  defp maybe_add_companion(acc, :lib, name, content) do
    if runtime_shared_library?(name) do
      %{acc | companions: [{:lib, name, content} | acc.companions]}
    else
      acc
    end
  end

  defp runtime_shared_library?(name) do
    name == "libbinaryen.dylib" or
      name == "libbinaryen.so" or
      String.starts_with?(name, "libbinaryen.so.")
  end

  defp write_binaryen_files(root, main_path, %{main: main_content, companions: companions}) do
    with :ok <- write_companions(root, companions) do
      write_atomic_file(main_path, main_content, 0o755)
    end
  end

  defp write_companions(root, companions) do
    Enum.reduce_while(companions, :ok, fn {dir, name, content}, :ok ->
      destination = Path.join([root, Atom.to_string(dir), name])

      case write_atomic_file(destination, content, 0o755) do
        :ok -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp write_atomic_file(destination, content, mode) do
    parent = Path.dirname(destination)

    with :ok <- File.mkdir_p(parent),
         {:ok, temporary} <- Publication.temporary_file(parent, ".tmp-wasm-opt-") do
      try do
        with :ok <- File.write(temporary, content),
             :ok <- File.chmod(temporary, mode),
             :ok <- File.rename(temporary, destination) do
          :ok
        else
          {:error, reason} ->
            error(
              :cache_unavailable,
              "could not write #{destination}: #{:file.format_error(reason)}"
            )
        end
      after
        File.rm(temporary)
      end
    else
      {:error, reason} ->
        error(
          :cache_unavailable,
          "could not create the wasm-opt cache directory: #{:file.format_error(reason)}"
        )
    end
  end

  defp rustup_tool_path(tool, options) do
    rustup = rustup_path(options)
    directory = Keyword.get(options, :cd, File.cwd!())

    if project_toolchain?(directory) do
      fallback = rustup |> Path.expand(directory) |> Path.dirname() |> Path.join(tool)

      if Path.type(rustup) == :absolute and File.regular?(rustup) do
        case Process.run(rustup, ["which", tool],
               cd: directory,
               timeout: Keyword.get(options, :timeout, 30_000),
               output_limit: 4_096,
               env: Keyword.get(options, :process_env, [])
             ) do
          {:ok, %{status: 0, output: output}} ->
            path = String.trim(output)

            if Path.type(path) == :absolute and File.regular?(path), do: path, else: fallback

          _ ->
            fallback
        end
      else
        fallback
      end
    end
  end

  defp project_toolchain?(directory) do
    File.regular?(Path.join(directory, "rust-toolchain.toml")) or
      File.regular?(Path.join(directory, "rust-toolchain"))
  end

  defp path_separator do
    case :os.type() do
      {:win32, _name} -> ";"
      _type -> ":"
    end
  end

  defp check_cargo_version(path, options) do
    case Process.run(path, ["--version"],
           cd: Keyword.get(options, :cd, File.cwd!()),
           timeout: Keyword.get(options, :timeout, 30_000),
           output_limit: 4_096,
           env: Keyword.get(options, :process_env, [])
         ) do
      {:ok, %{status: 0, output: output}} ->
        parse_cargo_version(path, output)

      {:ok, result} ->
        error(
          :cargo_not_ready,
          "cargo at #{path} failed its readiness check with status #{result.status}",
          output: result.output
        )

      {:error, reason} ->
        process_error(:cargo_not_ready, "cargo at #{path} failed its readiness check", reason)
    end
  end

  defp parse_cargo_version(path, output) do
    case output |> String.trim() |> String.split(~r/\s+/, trim: true) do
      ["cargo", version | _rest] ->
        case Version.parse(version) do
          {:ok, _version} -> {:ok, version}
          :error -> invalid_cargo_version(path, output)
        end

      _ ->
        invalid_cargo_version(path, output)
    end
  end

  defp invalid_cargo_version(path, output) do
    reported = String.trim(output)
    suffix = if reported == "", do: "", else: "; reported: #{reported}"

    error(:cargo_not_ready, "cargo at #{path} returned an invalid version#{suffix}",
      output: output
    )
  end

  defp cache_home(environment) do
    case environment["XDG_CACHE_HOME"] do
      path when is_binary(path) and path != "" ->
        if Path.type(path) == :absolute, do: path, else: fallback_cache_home(environment)

      _ ->
        fallback_cache_home(environment)
    end
  end

  defp fallback_cache_home(environment) do
    case environment["HOME"] do
      path when is_binary(path) and path != "" ->
        if Path.type(path) == :absolute,
          do: Path.join(path, ".cache"),
          else: Path.join(System.user_home!(), ".cache")

      _ ->
        Path.join(System.user_home!(), ".cache")
    end
  end

  defp process_error(kind, operation, :timeout),
    do: error(kind, "#{operation} timed out")

  defp process_error(kind, operation, :output_limit),
    do: error(kind, "#{operation} exceeded the output limit")

  defp process_error(kind, operation, {:start, reason}),
    do: error(kind, "#{operation} could not start: #{Exception.message(reason)}")

  defp process_error(_kind, operation, {:invalid_option, option}),
    do: error(:invalid_option, "invalid #{operation} process option: #{option}")

  defp error(kind, message, options \\ []),
    do: {:error, Error.new(kind, message, options)}
end
