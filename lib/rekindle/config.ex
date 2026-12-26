defmodule Rekindle.Config do
  @moduledoc false

  alias Rekindle.Config.{Error, Target}
  alias Rekindle.Config.Worker
  alias Rekindle.Plugin

  @target_names [:web, :desktop]
  @config_keys [:plugin, :targets, :public_dir, :client_path]
  @target_keys [:package, :binary, :features, :profiles, :workers, :wasm_opt]
  @worker_keys [:package, :binary, :features, :wasm_opt]
  @profile_names [:dev, :release]
  @application_config_key :"Elixir.Rekindle"
  @default_client_path "crates/app"
  @default_wasm_opt_args [
    "-Oz",
    "--enable-bulk-memory",
    "--enable-nontrapping-float-to-int",
    "--enable-sign-ext",
    "--enable-mutable-globals",
    "--enable-simd",
    "--enable-reference-types",
    "--enable-multivalue",
    "--strip-debug",
    "--strip-producers"
  ]

  @enforce_keys [:otp_app, :root, :client_path, :client_root, :plugin, :targets, :public_dir]
  defstruct [:otp_app, :root, :client_path, :client_root, :plugin, :targets, :public_dir]

  @type t :: %__MODULE__{
          otp_app: atom(),
          root: Path.t(),
          client_path: Path.t(),
          client_root: Path.t(),
          plugin: Plugin.configured(),
          targets: %{optional(:web | :desktop) => Target.t()},
          public_dir: Path.t()
        }

  @spec load(atom(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def load(otp_app, options \\ []) when is_atom(otp_app) do
    root = options |> Keyword.get(:project_root, File.cwd!()) |> Path.expand()

    with {:ok, config} <- fetch(otp_app),
         {:ok, parsed} <- parse(config) do
      {:ok,
       %__MODULE__{
         otp_app: otp_app,
         root: root,
         client_path: parsed.client_path,
         client_root: Path.join(root, parsed.client_path),
         plugin: parsed.plugin,
         targets: parsed.targets,
         public_dir: Path.expand(parsed.public_dir, root)
       }}
    end
  end

  @doc "Returns the client path used when `:client_path` is not configured."
  @spec default_client_path() :: Path.t()
  def default_client_path, do: @default_client_path

  @doc "Returns the default `wasm-opt` arguments used when `wasm_opt: true` is configured."
  @spec default_wasm_opt_args() :: [String.t()]
  def default_wasm_opt_args, do: @default_wasm_opt_args

  @doc false
  @spec web_uses_wasm_opt?(t()) :: boolean()
  def web_uses_wasm_opt?(%__MODULE__{targets: %{web: %Target{} = target}}),
    do: Target.wasm_opt_enabled?(target)

  def web_uses_wasm_opt?(%__MODULE__{}), do: false

  @doc false
  @spec validate(keyword()) :: :ok | {:error, Error.t()}
  def validate(config) do
    case parse(config) do
      {:ok, _parsed} -> :ok
      {:error, %Error{} = error} -> {:error, error}
    end
  end

  defp parse(config) do
    with :ok <- keyword(config, "Rekindle configuration"),
         :ok <- unique_keys(config, "Rekindle configuration"),
         :ok <- known_keys(config, @config_keys, "Rekindle configuration"),
         {:ok, plugin} <- plugin(config),
         {:ok, client_path} <- client_path(config),
         {:ok, targets} <- targets(config, client_path),
         {:ok, public_dir} <- public_dir(config) do
      {:ok, %{plugin: plugin, client_path: client_path, targets: targets, public_dir: public_dir}}
    end
  end

  @doc false
  @spec client_path(keyword()) :: {:ok, Path.t()} | {:error, Error.t()}
  def client_path(config) do
    value = Keyword.get(config, :client_path, @default_client_path)

    with true <- is_binary(value) and value != "",
         false <- String.contains?(value, "\\"),
         :relative <- Path.type(value),
         segments = String.split(value, "/"),
         false <- Enum.any?(segments, &(&1 in ["", ".", ".."])),
         true <- Regex.match?(~r/\A[A-Za-z][A-Za-z0-9_-]*\z/, List.last(segments)) do
      {:ok, value}
    else
      _invalid ->
        error(
          :invalid_client_path,
          "expected :client_path to be a relative path such as \"crates/app\", without empty, \".\" or \"..\" segments, whose last segment is a valid Cargo package name; got: #{inspect(value)}"
        )
    end
  end

  defp public_dir(config) do
    case Keyword.get(config, :public_dir, "priv/static") do
      "priv/static" = value ->
        {:ok, value}

      value when is_binary(value) and value != "" ->
        if Path.type(value) == :absolute do
          {:ok, value}
        else
          invalid_public_dir(value)
        end

      value ->
        invalid_public_dir(value)
    end
  end

  defp invalid_public_dir(value) do
    error(
      :invalid_public_dir,
      ~s(expected :public_dir to be "priv/static" or an absolute path, got: #{inspect(value)})
    )
  end

  defp fetch(otp_app) do
    case Application.fetch_env(otp_app, @application_config_key) do
      {:ok, config} ->
        {:ok, config}

      :error ->
        error(
          :missing_configuration,
          "Rekindle is not configured for #{inspect(otp_app)}; run the installer or add the application configuration"
        )
    end
  end

  defp plugin(config) do
    case Keyword.fetch(config, :plugin) do
      {:ok, value} ->
        case Plugin.load(value) do
          {:ok, _loaded} -> {:ok, value}
          {:error, message} -> error(:invalid_plugin, message)
        end

      :error ->
        error(:missing_plugin, "Rekindle configuration requires :plugin")
    end
  end

  defp targets(config, client_path) do
    case Keyword.fetch(config, :targets) do
      {:ok, []} ->
        error(:missing_targets, "Rekindle configuration must enable :web, :desktop, or both")

      {:ok, value} ->
        with :ok <- keyword(value, ":targets"),
             :ok <- unique_keys(value, ":targets"),
             :ok <- known_keys(value, @target_names, ":targets") do
          Enum.reduce_while(value, {:ok, %{}}, fn {name, target_config}, {:ok, targets} ->
            case target(name, target_config, client_path) do
              {:ok, target} -> {:cont, {:ok, Map.put(targets, name, target)}}
              {:error, error} -> {:halt, {:error, error}}
            end
          end)
        end

      :error ->
        error(:missing_targets, "Rekindle configuration requires :targets")
    end
  end

  defp target(name, config, client_path) do
    with :ok <- keyword(config, "#{name} target"),
         :ok <- unique_keys(config, "#{name} target"),
         :ok <- known_keys(config, @target_keys, "#{name} target"),
         {:ok, package} <- optional_string(config, :package, name),
         {:ok, binary} <- optional_string(config, :binary, name),
         {:ok, features} <- features(config, name),
         {:ok, profiles} <- profiles(config, name),
         {:ok, wasm_opt} <- wasm_opt(config, name),
         {:ok, workers} <- workers(config, name, wasm_opt) do
      {:ok,
       %Target{
         name: name,
         entry: Path.join([client_path, "src", "bin", "#{name}.rs"]),
         package: package,
         binary: binary,
         features: features,
         profiles: profiles,
         workers: workers,
         wasm_opt: wasm_opt
       }}
    end
  end

  defp wasm_opt(config, :desktop) do
    if Keyword.has_key?(config, :wasm_opt) do
      error(:desktop_wasm_opt, "wasm_opt is only supported for the :web target")
    else
      {:ok, false}
    end
  end

  defp wasm_opt(config, :web) do
    case Keyword.fetch(config, :wasm_opt) do
      :error -> {:ok, false}
      {:ok, value} -> parse_wasm_opt(value, "web")
    end
  end

  defp parse_wasm_opt(false, _label), do: {:ok, false}
  defp parse_wasm_opt(true, _label), do: {:ok, @default_wasm_opt_args}

  defp parse_wasm_opt(value, label) when is_list(value) do
    with :ok <- keyword(value, "#{label} :wasm_opt"),
         :ok <- unique_keys(value, "#{label} :wasm_opt"),
         :ok <- known_keys(value, [:args], "#{label} :wasm_opt"),
         {:ok, args} <- fetch_wasm_opt_args(value, label) do
      {:ok, args}
    end
  end

  defp parse_wasm_opt(value, label) do
    error(
      :invalid_wasm_opt,
      "expected #{label} :wasm_opt to be a boolean or [args: [...]], got: #{inspect(value)}"
    )
  end

  defp fetch_wasm_opt_args(config, label) do
    case Keyword.fetch(config, :args) do
      {:ok, [_ | _] = args} ->
        cond do
          not Enum.all?(args, &(is_binary(&1) and String.trim(&1) != "")) ->
            error(
              :invalid_wasm_opt,
              "expected #{label} :wasm_opt :args to be a non-empty list of non-empty strings"
            )

          Enum.any?(args, &reserved_wasm_opt_arg?/1) ->
            error(
              :invalid_wasm_opt,
              "#{label} :wasm_opt :args must not specify output flags (-o, --output) or --"
            )

          true ->
            {:ok, args}
        end

      _ ->
        error(
          :invalid_wasm_opt,
          "expected #{label} :wasm_opt :args to be a non-empty list of non-empty strings"
        )
    end
  end

  defp reserved_wasm_opt_arg?(arg) do
    arg in ["-o", "--output", "--"] or String.starts_with?(arg, ["-o=", "--output="])
  end

  defp workers(config, :desktop, _wasm_opt) do
    if Keyword.has_key?(config, :workers) do
      error(:desktop_workers, "auxiliary workers are only supported for the :web target")
    else
      {:ok, []}
    end
  end

  defp workers(config, :web, parent_wasm_opt) do
    case Keyword.get(config, :workers, []) do
      [] ->
        {:ok, []}

      value ->
        with :ok <- keyword(value, "web :workers"),
             :ok <- unique_keys(value, "web :workers") do
          Enum.reduce_while(value, {:ok, []}, fn {name, worker_config}, {:ok, workers} ->
            case worker(name, worker_config, :web, parent_wasm_opt) do
              {:ok, worker} -> {:cont, {:ok, [worker | workers]}}
              {:error, error} -> {:halt, {:error, error}}
            end
          end)
          |> case do
            {:ok, workers} -> {:ok, Enum.reverse(workers)}
            {:error, error} -> {:error, error}
          end
        end
    end
  end

  defp worker(name, config, target, parent_wasm_opt) do
    with {:ok, name} <- worker_name(name, target),
         :ok <- keyword(config, "#{target} worker #{inspect(name)}"),
         :ok <- unique_keys(config, "#{target} worker #{inspect(name)}"),
         :ok <- known_keys(config, @worker_keys, "#{target} worker #{inspect(name)}"),
         {:ok, package} <- optional_string(config, :package, "#{target} worker #{inspect(name)}"),
         {:ok, binary} <- optional_string(config, :binary, "#{target} worker #{inspect(name)}"),
         {:ok, features} <- worker_features(config, target, name),
         {:ok, wasm_opt} <- worker_wasm_opt(config, target, name, parent_wasm_opt) do
      {:ok,
       %Worker{
         name: name,
         package: package,
         binary: binary,
         features: features,
         wasm_opt: wasm_opt
       }}
    end
  end

  defp worker_wasm_opt(config, target, name, inherited) do
    case Keyword.fetch(config, :wasm_opt) do
      :error -> {:ok, inherited}
      {:ok, value} -> parse_wasm_opt(value, "#{target} worker #{inspect(name)}")
    end
  end

  defp worker_name(name, target) when is_atom(name) do
    name = Atom.to_string(name)

    if Regex.match?(~r/\A[a-z][a-z0-9-]*\z/, name) do
      {:ok, name}
    else
      error(
        :invalid_worker_name,
        "expected #{target} worker names to match [a-z][a-z0-9-]* and be non-empty, got: #{inspect(name)}"
      )
    end
  end

  defp worker_name(name, target) do
    error(
      :invalid_worker_name,
      "expected #{target} worker names to be atoms, got: #{inspect(name)}"
    )
  end

  defp worker_features(config, target, name) do
    value = Keyword.get(config, :features, [Atom.to_string(target)])

    if is_list(value) and Enum.all?(value, &(is_binary(&1) and &1 != "")) do
      {:ok, value}
    else
      error(
        :invalid_features,
        "expected #{target} worker #{inspect(name)} :features to be a list of non-empty strings"
      )
    end
  end

  defp features(config, target) do
    value =
      case Keyword.fetch(config, :features) do
        {:ok, features} -> features
        :error -> [Atom.to_string(target)]
      end

    if is_list(value) and Enum.all?(value, &(is_binary(&1) and &1 != "")) do
      {:ok, value}
    else
      error(:invalid_features, "expected #{target} :features to be a list of non-empty strings")
    end
  end

  defp profiles(config, target) do
    value = Keyword.get(config, :profiles, dev: "dev", release: "release")

    with :ok <- keyword(value, "#{target} :profiles"),
         :ok <- unique_keys(value, "#{target} :profiles"),
         :ok <- known_keys(value, @profile_names, "#{target} :profiles"),
         true <-
           Enum.all?(@profile_names, fn name ->
             case Keyword.fetch(value, name) do
               {:ok, profile} -> is_binary(profile) and profile != ""
               :error -> false
             end
           end) do
      {:ok, Map.new(value)}
    else
      false ->
        error(
          :invalid_profiles,
          "expected #{target} :profiles to contain non-empty :dev and :release values"
        )

      {:error, %Error{} = error} ->
        {:error, error}
    end
  end

  defp optional_string(config, key, target) do
    case Keyword.get(config, key) do
      nil ->
        {:ok, nil}

      value when is_binary(value) and value != "" ->
        {:ok, value}

      value ->
        error(
          :"invalid_#{key}",
          "expected #{target} :#{key} to be a non-empty string, got: #{inspect(value)}"
        )
    end
  end

  defp keyword(value, label) do
    if Keyword.keyword?(value),
      do: :ok,
      else: error(:invalid_configuration, "expected #{label} to be a keyword list")
  end

  defp unique_keys(value, label) do
    keys = Keyword.keys(value)

    if length(keys) == MapSet.size(MapSet.new(keys)),
      do: :ok,
      else: error(:duplicate_key, "#{label} contains a duplicate key")
  end

  defp known_keys(value, allowed, label) do
    case Keyword.keys(value) -- allowed do
      [] -> :ok
      unknown -> error(:unknown_key, "#{label} contains unknown keys: #{inspect(unknown)}")
    end
  end

  defp error(kind, message), do: {:error, Error.new(kind, message)}
end
