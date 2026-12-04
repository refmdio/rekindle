defmodule Rekindle.Config do
  @moduledoc false

  alias Rekindle.Config.{Error, Target}
  alias Rekindle.Config.Worker
  alias Rekindle.Plugin

  @target_names [:web, :desktop]
  @config_keys [:plugin, :targets, :public_dir, :client_path]
  @target_keys [:package, :binary, :features, :profiles, :workers]
  @worker_keys [:package, :binary, :features]
  @profile_names [:dev, :release]
  @application_config_key :"Elixir.Rekindle"
  @default_client_path "crates/app"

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
         {:ok, workers} <- workers(config, name) do
      {:ok,
       %Target{
         name: name,
         entry: Path.join([client_path, "src", "bin", "#{name}.rs"]),
         package: package,
         binary: binary,
         features: features,
         profiles: profiles,
         workers: workers
       }}
    end
  end

  defp workers(config, :desktop) do
    if Keyword.has_key?(config, :workers) do
      error(:desktop_workers, "auxiliary workers are only supported for the :web target")
    else
      {:ok, []}
    end
  end

  defp workers(config, :web) do
    case Keyword.get(config, :workers, []) do
      [] ->
        {:ok, []}

      value ->
        with :ok <- keyword(value, "web :workers"),
             :ok <- unique_keys(value, "web :workers") do
          Enum.reduce_while(value, {:ok, []}, fn {name, worker_config}, {:ok, workers} ->
            case worker(name, worker_config, :web) do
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

  defp worker(name, config, target) do
    with {:ok, name} <- worker_name(name, target),
         :ok <- keyword(config, "#{target} worker #{inspect(name)}"),
         :ok <- unique_keys(config, "#{target} worker #{inspect(name)}"),
         :ok <- known_keys(config, @worker_keys, "#{target} worker #{inspect(name)}"),
         {:ok, package} <- optional_string(config, :package, "#{target} worker #{inspect(name)}"),
         {:ok, binary} <- optional_string(config, :binary, "#{target} worker #{inspect(name)}"),
         {:ok, features} <- worker_features(config, target, name) do
      {:ok,
       %Worker{
         name: name,
         package: package,
         binary: binary,
         features: features
       }}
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
