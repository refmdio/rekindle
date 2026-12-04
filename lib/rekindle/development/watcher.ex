defmodule Rekindle.Development.Watcher do
  @moduledoc false

  use GenServer

  alias Rekindle.Cargo.Metadata

  @manifests ["Cargo.toml", "Cargo.lock", "rust-toolchain.toml"]
  @default_poll_interval 1_000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options) do
    GenServer.start_link(__MODULE__, options, Keyword.take(options, [:name]))
  end

  @impl GenServer
  def init(options) do
    root = options |> Keyword.fetch!(:root) |> Path.expand()
    project = Keyword.get(options, :project)
    directories = Keyword.get(options, :directories, [root])

    with {:ok, file_system} <- watch(directories) do
      send(self(), :initial_build)

      state = %{
        file_system: file_system,
        directories: directories,
        builder: Keyword.fetch!(options, :builder),
        root: root,
        project: project,
        target_directory:
          options |> Keyword.get(:target_directory, Path.join(root, "target")) |> Path.expand(),
        poll_interval: Keyword.get(options, :poll_interval, @default_poll_interval),
        manifests: manifest_stamps(project)
      }

      schedule_poll(state)
      {:ok, state}
    end
  end

  @impl GenServer
  def handle_info(:initial_build, state) do
    Rekindle.Development.Builder.rebuild(state.builder)
    {:noreply, state}
  end

  def handle_info({:file_event, source, {path, _events}}, %{file_system: source} = state) do
    state = if Path.basename(path) == "Cargo.toml", do: refresh(state), else: state

    case targets(state.root, path, state.target_directory) do
      [] -> :ok
      targets -> Rekindle.Development.Builder.rebuild(state.builder, targets)
    end

    {:noreply, state}
  end

  def handle_info({:file_event, source, :stop}, %{file_system: source} = state) do
    {:stop, :watcher_stopped, state}
  end

  def handle_info({:file_event, _previous, _event}, state), do: {:noreply, state}

  def handle_info(:poll_manifests, state) do
    stamps = manifest_stamps(state.project)

    state =
      if stamps == state.manifests do
        state
      else
        Rekindle.Development.Builder.rebuild(state.builder)
        refresh(%{state | manifests: stamps})
      end

    schedule_poll(state)
    {:noreply, state}
  end

  @doc false
  @spec targets(Path.t(), Path.t()) :: [:web | :desktop]
  def targets(root, path), do: targets(root, path, Path.join(root, "target"))

  @doc false
  @spec targets(Path.t(), Path.t(), Path.t()) :: [:web | :desktop]
  def targets(root, path, target_directory) do
    expanded = Path.expand(path)

    cond do
      inside?(expanded, target_directory) ->
        []

      git_path?(expanded) ->
        []

      inside?(expanded, root) ->
        expanded |> Path.relative_to(Path.expand(root)) |> client_targets()

      true ->
        [:web, :desktop]
    end
  end

  # Re-reads the workspace members and watches their directories, so crates
  # added to the workspace are watched without restarting development.
  defp refresh(%{project: nil} = state), do: state

  defp refresh(state) do
    with {:ok, metadata} <- Metadata.load(state.project),
         directories when directories != state.directories <-
           Metadata.member_directories(metadata),
         {:ok, file_system} <- watch(directories) do
      GenServer.stop(state.file_system)
      %{state | file_system: file_system, directories: directories}
    else
      _unchanged_or_failed -> state
    end
  end

  defp watch(directories) do
    with {:ok, file_system} <- FileSystem.start_link(dirs: directories) do
      :ok = FileSystem.subscribe(file_system)
      {:ok, file_system}
    end
  end

  defp schedule_poll(%{project: nil}), do: :ok
  defp schedule_poll(state), do: Process.send_after(self(), :poll_manifests, state.poll_interval)

  defp manifest_stamps(nil), do: nil

  defp manifest_stamps(project) do
    Map.new(@manifests, fn name ->
      path = Path.join(project.root, name)

      stamp =
        case File.read(path) do
          {:ok, contents} -> :erlang.md5(contents)
          {:error, _reason} -> :missing
        end

      {name, stamp}
    end)
  end

  defp client_targets(relative) do
    cond do
      relative == "public" or String.starts_with?(relative, "public/") -> [:web]
      relative == "src/bin/web.rs" -> [:web]
      relative == "src/bin/desktop.rs" -> [:desktop]
      true -> [:web, :desktop]
    end
  end

  defp git_path?(path), do: ".git" in Path.split(path)

  defp inside?(path, directory) do
    directory = Path.expand(directory)
    path == directory or String.starts_with?(path, directory <> "/")
  end
end
