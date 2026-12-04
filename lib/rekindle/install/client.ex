defmodule Rekindle.Install.Client do
  @moduledoc false

  alias Rekindle.Plugin
  alias Rekindle.Plugin.Cargo

  @type target :: :web | :desktop

  @template_package "app"

  @doc """
  Renders the files of a new Rust workspace whose client package lives at
  `client_path`. Paths in the result are relative to the project root.
  """
  @spec render(Plugin.configured(), [target()], Path.t()) ::
          {:ok, %{String.t() => String.t()}} | {:error, String.t()}
  def render(plugin, targets, client_path) do
    spec = Plugin.spec(plugin)
    package = Path.basename(client_path)

    client_files =
      spec.files
      |> Map.new(fn {destination, source} ->
        {destination, Rekindle.Priv.read!(spec.source, source)}
      end)
      |> Map.merge(
        Map.new(targets, fn target ->
          source = Map.fetch!(spec.entries, target)
          entry = spec.source |> Rekindle.Priv.read!(source) |> rename_crate(package)
          {"src/bin/#{target}.rs", entry}
        end)
      )
      |> Map.put("Cargo.toml", Cargo.render(spec.cargo, targets, package))
      |> Map.new(fn {relative, contents} -> {Path.join(client_path, relative), contents} end)

    root_files = %{
      "Cargo.toml" => Cargo.render_workspace(spec.cargo, client_path),
      "rust-toolchain.toml" => toolchain(spec.toolchain, targets)
    }

    with {:ok, root_files} <- put_lockfile(root_files, spec, package) do
      {:ok, Map.merge(client_files, root_files)}
    end
  end

  # Target entries call the client library as `app::...`.
  defp rename_crate(source, @template_package), do: source

  defp rename_crate(source, package) do
    Regex.replace(~r/\bapp::/, source, String.replace(package, "-", "_") <> "::")
  end

  @doc """
  Returns the plugin's binary assets as project-relative destinations mapped
  to their source paths.
  """
  @spec assets(Plugin.configured(), Path.t()) :: %{String.t() => Path.t()}
  def assets(plugin, client_path) do
    spec = Plugin.spec(plugin)

    Map.new(spec.assets, fn {destination, source} ->
      {Path.join(client_path, destination), Rekindle.Priv.path(spec.source, source)}
    end)
  end

  defp put_lockfile(files, %{lockfile: nil}, _package), do: {:ok, files}

  defp put_lockfile(files, spec, package) do
    with {:ok, lockfile} <- spec.source |> Rekindle.Priv.read!(spec.lockfile) |> rename(package) do
      {:ok, Map.put(files, "Cargo.lock", lockfile)}
    end
  end

  @doc """
  Renames the template's client package in a `Cargo.lock` and keeps the
  packages in Cargo's name order.
  """
  @spec rename(String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def rename(lockfile, @template_package), do: {:ok, lockfile}

  def rename(lockfile, package) do
    [header | blocks] = String.split(lockfile, "\n[[package]]\n")

    {client, dependencies} =
      Enum.split_with(blocks, &(block_name(&1) == @template_package and local?(&1)))

    cond do
      length(client) != 1 ->
        {:error, "the plugin lockfile does not contain the client package"}

      Enum.any?(dependencies, &(block_name(&1) == package)) ->
        {:error, "the client package name #{inspect(package)} is also a dependency name"}

      true ->
        [block] = client

        renamed =
          String.replace(
            block,
            ~s(name = "#{@template_package}"),
            ~s(name = "#{package}"),
            global: false
          )

        {before, rest} = Enum.split_while(dependencies, &(block_name(&1) < package))
        blocks = before ++ [renamed | rest]
        {:ok, Enum.join([header | blocks], "\n[[package]]\n")}
    end
  end

  defp block_name(block) do
    case Regex.run(~r/\Aname = "([^"]+)"/, block) do
      [_line, name] -> name
      nil -> nil
    end
  end

  defp local?(block), do: not String.contains?(block, "\nsource = ")

  defp toolchain(channel, targets) do
    rust_targets = if :web in targets, do: ["wasm32-unknown-unknown"], else: []

    """
    [toolchain]
    channel = #{inspect(channel)}
    targets = #{inspect(rust_targets)}
    components = ["rustfmt", "clippy"]
    """
  end
end
