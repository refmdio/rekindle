defmodule Rekindle.Development.Core do
  @moduledoc false

  use Supervisor

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(options) do
    Supervisor.start_link(__MODULE__, options, Keyword.take(options, [:name]))
  end

  @impl Supervisor
  def init(options) do
    builder = Keyword.fetch!(options, :builder)
    client_root = Keyword.fetch!(options, :client_root)

    children = [
      {Rekindle.Development.Builder,
       name: builder,
       otp_app: Keyword.fetch!(options, :otp_app),
       project_root: Keyword.fetch!(options, :project_root),
       targets: Keyword.fetch!(options, :targets),
       notify: Keyword.fetch!(options, :notify)},
      {Rekindle.Development.Watcher,
       builder: builder,
       root: client_root,
       project: Keyword.get(options, :project),
       directories: Keyword.get(options, :watch_directories, [client_root]),
       target_directory: Keyword.fetch!(options, :target_directory)}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
