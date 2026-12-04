defmodule Mix.Tasks.Rekindle.Assets do
  @shortdoc "Copy the plugin's binary assets into the Rust client"
  @moduledoc """
  Copies the binary assets declared by the configured plugin, such as fonts,
  into the client package.

      mix rekindle.assets

  Existing files are never overwritten. The installer runs this task after it
  writes the generated text files, because binary files must be copied byte for
  byte.
  """

  use Mix.Task

  @impl Mix.Task
  def run(_argv) do
    Mix.Task.run("loadconfig")
    otp_app = Mix.Project.config()[:app]

    case Rekindle.Config.load(otp_app, project_root: File.cwd!()) do
      {:ok, project} ->
        project.plugin
        |> Rekindle.Install.Client.assets(project.client_path)
        |> Enum.sort()
        |> Enum.each(fn {destination, source} -> copy(project.root, destination, source) end)

      {:error, error} ->
        Mix.raise(Exception.message(error))
    end
  end

  defp copy(root, destination, source) do
    path = Path.join(root, destination)

    if File.exists?(path) do
      Mix.shell().info("#{destination} already exists; keeping it")
    else
      File.mkdir_p!(Path.dirname(path))
      File.cp!(source, path)
      Mix.shell().info("Created #{destination}")
    end
  end
end
