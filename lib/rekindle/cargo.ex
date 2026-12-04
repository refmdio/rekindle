defmodule Rekindle.Cargo do
  @moduledoc false

  alias Rekindle.Cargo.{Error, Messages, Metadata}
  alias Rekindle.Config.Target
  alias Rekindle.Diagnostic
  alias Rekindle.Toolchain.Process

  @enforce_keys [:artifact, :package, :binary, :target, :target_directory, :diagnostics]
  defstruct [:artifact, :package, :binary, :target, :target_directory, :diagnostics, output: ""]

  @type t :: %__MODULE__{
          artifact: Path.t(),
          package: String.t(),
          binary: String.t(),
          target: String.t(),
          target_directory: Path.t(),
          diagnostics: [Diagnostic.t()],
          output: String.t()
        }

  @spec build(Rekindle.Config.t(), Target.t(), :dev | :release, keyword()) ::
          {:ok, t()} | {:error, Error.t()}
  def build(project, %Target{} = target, profile, options \\ []) do
    with {:ok, metadata} <- Metadata.load(project, options),
         {:ok, package, binary} <- resolve(metadata, project, target),
         {:ok, process, rust_target} <-
           execute(project, target, profile, package, binary, options),
         {:ok, artifact, diagnostics, output} <-
           Messages.decode(process, package.id, binary, target.name) do
      {:ok,
       %__MODULE__{
         artifact: artifact,
         package: package.name,
         binary: binary,
         target: rust_target,
         target_directory: metadata.target_directory,
         diagnostics: diagnostics,
         output: output
       }}
    end
  end

  @spec build_worker(
          Rekindle.Config.t(),
          Target.t(),
          Rekindle.Config.Worker.t(),
          :dev | :release,
          keyword()
        ) :: {:ok, t()} | {:error, Error.t()}
  def build_worker(
        project,
        %Target{} = target,
        %Rekindle.Config.Worker{} = worker,
        profile,
        options \\ []
      ) do
    with {:ok, metadata} <- Metadata.load(project, options),
         {:ok, package, binary} <- resolve_worker(metadata, project, target, worker),
         {:ok, process, rust_target} <-
           execute_worker(project, target, profile, package, binary, worker.features, options),
         {:ok, artifact, diagnostics, output} <-
           Messages.decode(process, package.id, binary, :web) do
      {:ok,
       %__MODULE__{
         artifact: artifact,
         package: package.name,
         binary: binary,
         target: rust_target,
         target_directory: metadata.target_directory,
         diagnostics: diagnostics,
         output: output
       }}
    end
  end

  @spec resolve(Metadata.t(), Rekindle.Config.t(), Target.t()) ::
          {:ok, Metadata.package(), String.t()} | {:error, Error.t()}
  def resolve(metadata, project, target) do
    workspace_packages =
      Enum.filter(metadata.packages, &MapSet.member?(metadata.workspace_members, &1.id))

    with {:ok, package} <- package(workspace_packages, target.package, project),
         {:ok, binary} <- binary(package, target) do
      {:ok, package, binary}
    end
  end

  # Without a configured package, select the package at the client path, or
  # the only package of the workspace.
  defp package(packages, nil, project) do
    client_manifest = Path.join(Path.expand(project.client_root), "Cargo.toml")

    case Enum.find(packages, &(Path.expand(&1.manifest_path) == client_manifest)) do
      nil -> only_package(packages)
      package -> {:ok, package}
    end
  end

  defp package(packages, name, _project), do: package(packages, name)

  defp only_package(packages) do
    case packages do
      [package] ->
        {:ok, package}

      [] ->
        error(:package_not_found, "Cargo metadata contains no workspace package")

      _ ->
        names = packages |> Enum.map(& &1.name) |> Enum.sort()

        error(
          :ambiguous_package,
          "multiple Cargo packages are available; configure :package from #{inspect(names)}"
        )
    end
  end

  defp package(packages, name) do
    case Enum.filter(packages, &(&1.name == name)) do
      [package] ->
        {:ok, package}

      [] ->
        error(:package_not_found, "Cargo package #{inspect(name)} was not found in the workspace")
    end
  end

  defp binary(package, target) do
    name = target.binary || Atom.to_string(target.name)

    candidates =
      Enum.filter(package.targets, fn candidate ->
        "bin" in candidate["kind"] and candidate["name"] == name
      end)

    case candidates do
      [candidate] ->
        {:ok, candidate["name"]}

      [] ->
        error(
          :binary_not_found,
          "Cargo package #{inspect(package.name)} has no binary named #{inspect(name)}"
        )

      _ ->
        error(
          :ambiguous_binary,
          "Cargo metadata returned multiple binaries named #{inspect(name)}"
        )
    end
  end

  defp resolve_worker(metadata, project, _target, worker) do
    workspace_packages =
      Enum.filter(metadata.packages, &MapSet.member?(metadata.workspace_members, &1.id))

    with {:ok, package} <- package(workspace_packages, worker.package, project),
         {:ok, binary} <- worker_binary(package, worker) do
      {:ok, package, binary}
    end
  end

  defp worker_binary(package, worker) do
    name = worker.binary || worker.name

    candidates =
      Enum.filter(package.targets, fn candidate ->
        "bin" in candidate["kind"] and candidate["name"] == name
      end)

    case candidates do
      [candidate] ->
        {:ok, candidate["name"]}

      [] ->
        error(
          :binary_not_found,
          "Cargo package #{inspect(package.name)} has no binary named #{inspect(name)}"
        )

      _ ->
        error(
          :ambiguous_binary,
          "Cargo metadata returned multiple binaries named #{inspect(name)}"
        )
    end
  end

  defp execute_worker(project, target, profile, package, binary, features, options) do
    options = Keyword.put(options, :cd, project.root)
    executable = Rekindle.Toolchain.cargo_path(options)

    base_arguments = [
      "build",
      "--manifest-path",
      Path.join(project.client_root, "Cargo.toml"),
      "--message-format=json-render-diagnostics",
      "--package",
      package.name,
      "--bin",
      binary,
      "--profile",
      Map.fetch!(target.profiles, profile)
    ]

    process_options = [
      cd: project.root,
      timeout: Keyword.get(options, :timeout, :infinity),
      output_limit: Keyword.get(options, :output_limit, 8_000_000),
      env: Rekindle.Toolchain.cargo_environment(options)
    ]

    with {:ok, arguments, rust_target} <-
           target_arguments(base_arguments, :web, options) do
      arguments = feature_arguments(arguments, features)

      case Process.run(executable, arguments, process_options) do
        {:ok, result} ->
          {:ok, result, rust_target}

        {:error, :timeout} ->
          error(:timeout, "cargo build timed out")

        {:error, :output_limit} ->
          error(:output_limit, "cargo build exceeded the output limit")

        {:error, {:start, reason}} ->
          error(:start_failed, "cargo build could not start: #{Exception.message(reason)}")

        {:error, {:invalid_option, option}} ->
          error(:invalid_option, "invalid cargo process option: #{option}")
      end
    end
  end

  defp execute(project, target, profile, package, binary, options) do
    options = Keyword.put(options, :cd, project.root)
    executable = Rekindle.Toolchain.cargo_path(options)

    base_arguments = [
      "build",
      "--manifest-path",
      Path.join(project.client_root, "Cargo.toml"),
      "--message-format=json-render-diagnostics",
      "--package",
      package.name,
      "--bin",
      binary,
      "--profile",
      Map.fetch!(target.profiles, profile)
    ]

    process_options = [
      cd: project.root,
      timeout: Keyword.get(options, :timeout, :infinity),
      output_limit: Keyword.get(options, :output_limit, 8_000_000),
      env: Rekindle.Toolchain.cargo_environment(options)
    ]

    with {:ok, arguments, rust_target} <-
           target_arguments(base_arguments, target.name, options) do
      arguments = feature_arguments(arguments, target.features)

      case Process.run(executable, arguments, process_options) do
        {:ok, result} ->
          {:ok, result, rust_target}

        {:error, :timeout} ->
          error(:timeout, "cargo build timed out")

        {:error, :output_limit} ->
          error(:output_limit, "cargo build exceeded the output limit")

        {:error, {:start, reason}} ->
          error(:start_failed, "cargo build could not start: #{Exception.message(reason)}")

        {:error, {:invalid_option, option}} ->
          error(:invalid_option, "invalid cargo process option: #{option}")
      end
    end
  end

  # The :timeout option bounds the Cargo build, not host target detection.
  defp target_arguments(arguments, target_name, options) do
    case Rekindle.Toolchain.target(target_name, Keyword.delete(options, :timeout)) do
      {:ok, target} ->
        {:ok, arguments ++ ["--target", target], target}

      {:error, error} ->
        error(:host_target, Exception.message(error))
    end
  end

  defp feature_arguments(arguments, []), do: arguments

  defp feature_arguments(arguments, features),
    do: arguments ++ ["--features", Enum.join(features, ",")]

  defp error(kind, message), do: {:error, Error.new(kind, message)}
end
