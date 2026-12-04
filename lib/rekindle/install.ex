if Code.ensure_loaded?(Igniter) do
  defmodule Rekindle.Install do
    @moduledoc """
    Installs Rekindle and generates the selected plugin's Rust client.

    External plugin packages can call `run/2` from their own Igniter task with
    the plugin module already selected:

        Rekindle.Install.run(igniter,
          plugin: MyUi.RekindlePlugin,
          targets: [:web, :desktop]
        )

    The regular Rekindle installer accepts the built-in `gpui`, `egui`,
    `slint`, and `iced` aliases. When it finds a Phoenix endpoint, it also
    installs the Web development and static delivery integration.
    """

    alias Igniter.Code.{Common, Function}
    alias Igniter.Project.{Application, TaskAliases}
    alias Igniter.Project.Config, as: ProjectConfig
    alias Rekindle.{Config, Plugin}
    alias Rekindle.Install.Client
    alias Rekindle.Phoenix.Install, as: PhoenixInstall

    @targets [:web, :desktop]

    @spec run(Igniter.t(), keyword()) :: Igniter.t()
    def run(igniter, options) do
      app = Application.app_name(igniter)

      with {:ok, requested} <- requested_selection(options),
           {:ok, existing} <- existing_selection(igniter, app),
           {:ok, client_path} <- select_client_path(requested, existing),
           manifest = Path.join(client_path, "Cargo.toml"),
           cargo_exists? = Igniter.exists?(igniter, manifest),
           igniter = include_if(igniter, manifest, cargo_exists?),
           {:ok, selection, mode} <- select(requested, existing, cargo_exists?, manifest),
           selection = Map.put(selection, :client_path, client_path),
           {:ok, files} <- generated_files(selection, mode),
           :ok <- validate_generated_paths(igniter, files),
           {:ok, igniter} <- validate_test_path(igniter, app),
           {igniter, endpoint} <- select_phoenix_endpoint(igniter, selection),
           {:ok, igniter, phoenix} <- prepare_phoenix(igniter, app, endpoint, selection) do
        install(igniter, app, endpoint, selection, files, phoenix)
      else
        {:error, message} -> Igniter.add_issue(igniter, message)
      end
    end

    defp include_if(igniter, path, true), do: Igniter.include_existing_file(igniter, path)
    defp include_if(igniter, _path, false), do: igniter

    defp select_client_path(requested, existing) do
      existing_path =
        existing && Keyword.get(existing.config, :client_path, Config.default_client_path())

      case {requested.client_path, existing_path} do
        {nil, nil} ->
          {:ok, Config.default_client_path()}

        {nil, path} ->
          {:ok, path}

        {path, nil} ->
          {:ok, path}

        {path, path} ->
          {:ok, path}

        {requested_path, path} ->
          {:error,
           "requested client path #{inspect(requested_path)} conflicts with existing Rekindle configuration #{inspect(path)}"}
      end
    end

    defp select_phoenix_endpoint(igniter, %{targets: targets}) do
      if :web in targets,
        do: Igniter.Libs.Phoenix.select_endpoint(igniter),
        else: {igniter, nil}
    end

    defp prepare_phoenix(igniter, app, endpoint, selection)
         when is_atom(endpoint) and not is_nil(endpoint),
         do: PhoenixInstall.prepare(igniter, app, endpoint, selection)

    defp prepare_phoenix(igniter, _app, _endpoint, %{targets: targets}) do
      igniter =
        if :web in targets do
          Igniter.add_warning(igniter, """
          No Phoenix endpoint was found. Mount Rekindle.DevServer in the development HTTP host and serve the configured public directory in production.
          """)
        else
          igniter
        end

      {:ok, igniter, nil}
    end

    defp requested_selection(options) do
      with {:ok, plugin} <- requested_plugin(options[:plugin]),
           {:ok, targets} <- requested_targets(options[:targets]),
           {:ok, client_path} <- requested_client_path(options[:client_path]) do
        {:ok, %{plugin: plugin, targets: targets, client_path: client_path}}
      end
    end

    defp requested_client_path(nil), do: {:ok, nil}

    defp requested_client_path(value) do
      case Config.client_path(client_path: value) do
        {:ok, path} -> {:ok, path}
        {:error, error} -> {:error, "invalid --client-path: " <> Exception.message(error)}
      end
    end

    defp requested_plugin(nil), do: {:ok, nil}

    defp requested_plugin(value) when is_atom(value) do
      case Plugin.builtin(value) do
        {:ok, module} -> {:ok, module}
        :error -> validate_requested_plugin(value)
      end
    end

    defp requested_plugin(value) when is_binary(value) do
      case Plugin.builtin(value) do
        {:ok, module} -> {:ok, module}
        :error -> {:error, plugin_error(value)}
      end
    end

    defp requested_plugin({_module, options} = value) when is_list(options),
      do: validate_requested_plugin(value)

    defp requested_plugin(value), do: {:error, plugin_error(value)}

    defp validate_requested_plugin(value) do
      case Plugin.load(value) do
        {:ok, _loaded} -> {:ok, value}
        {:error, _message} -> {:error, plugin_error(value)}
      end
    end

    defp plugin_error(value) do
      "expected --plugin to be gpui, egui, slint, or iced; got: #{inspect(value)}"
    end

    defp requested_targets(nil), do: {:ok, nil}
    defp requested_targets([]), do: {:ok, nil}

    defp requested_targets(values) when is_binary(values),
      do: values |> String.split(",", trim: true) |> requested_targets()

    defp requested_targets(values) when is_list(values) do
      names = Enum.map(values, &to_string/1)

      if names != [] and Enum.all?(names, &(&1 in ["web", "desktop"])) do
        {:ok, Enum.filter(@targets, &(Atom.to_string(&1) in names))}
      else
        {:error, "expected --targets to be web, desktop, or web,desktop"}
      end
    end

    defp requested_targets(_value),
      do: {:error, "expected --targets to be web, desktop, or web,desktop"}

    defp existing_selection(igniter, app) do
      config_path = Application.config_path(igniter)

      if Igniter.exists?(igniter, config_path) do
        read_existing_selection(igniter, app, config_path)
      else
        {:ok, nil}
      end
    end

    defp read_existing_selection(igniter, app, config_path) do
      igniter = Igniter.include_existing_file(igniter, config_path)
      source = Rewrite.source!(igniter.rewrite, config_path)
      zipper = source |> Rewrite.Source.get(:quoted) |> Sourceror.Zipper.zip()

      case Common.move_to(zipper, fn zipper ->
             Function.function_call?(zipper, :config, 3) and
               Function.argument_equals?(zipper, 0, app) and
               Function.argument_equals?(zipper, 1, Rekindle)
           end) do
        :error ->
          {:ok, nil}

        {:ok, zipper} ->
          with {:ok, zipper} <- Function.move_to_nth_argument(zipper, 2),
               {:ok, config} <- Common.expand_literal(zipper),
               :ok <- validate_existing_config(config),
               plugin <- Keyword.fetch!(config, :plugin),
               targets <- Keyword.fetch!(config, :targets) do
            {:ok,
             %{
               config: config,
               plugin: plugin,
               targets: Enum.filter(@targets, &Keyword.has_key?(targets, &1))
             }}
          else
            _ -> {:error, "existing Rekindle configuration is not a valid static selection"}
          end
      end
    end

    defp validate_existing_config(config) do
      case Config.validate(config) do
        :ok -> :ok
        {:error, _error} -> false
      end
    end

    defp select(requested, nil, false, _manifest) do
      {:ok,
       %{
         plugin: requested.plugin || Rekindle.Plugin.GPUI,
         targets: requested.targets || @targets
       }, :generate}
    end

    defp select(_requested, nil, true, manifest),
      do: {:error, "#{manifest} already exists; Rekindle will not overwrite it"}

    defp select(requested, existing, true, _manifest) do
      with :ok <- same_or_omitted(:plugin, requested.plugin, existing.plugin),
           :ok <- same_or_omitted(:targets, requested.targets, existing.targets) do
        {:ok, existing, :existing}
      end
    end

    defp select(_requested, _existing, false, manifest) do
      {:error, "Rekindle is configured but #{manifest} is missing"}
    end

    defp same_or_omitted(_name, nil, _existing), do: :ok
    defp same_or_omitted(_name, value, value), do: :ok

    defp same_or_omitted(name, requested, existing) do
      {:error,
       "requested #{name} #{inspect(requested)} conflicts with existing Rekindle configuration #{inspect(existing)}"}
    end

    defp generated_files(_selection, :existing), do: {:ok, %{}}

    defp generated_files(selection, :generate) do
      with {:ok, files} <-
             Client.render(selection.plugin, selection.targets, selection.client_path) do
        {:ok, Map.put(files, :assets, Client.assets(selection.plugin, selection.client_path))}
      end
    end

    defp validate_generated_paths(igniter, files) do
      {assets, files} = Map.pop(files, :assets, %{})

      files
      |> Map.keys()
      |> Kernel.++(Map.keys(assets))
      |> Enum.sort()
      |> Enum.find(&Igniter.exists?(igniter, &1))
      |> case do
        nil -> :ok
        path -> {:error, "#{path} already exists; Rekindle will not overwrite it"}
      end
    end

    defp validate_test_path(igniter, app) do
      path = "test/rekindle_client_test.exs"

      if Igniter.exists?(igniter, path) do
        igniter = Igniter.include_existing_file(igniter, path)
        source = Rewrite.source!(igniter.rewrite, path)

        if test_invocation?(source, app) do
          {:ok, igniter}
        else
          {:error,
           "#{path} already exists; add Rekindle.Test.run!(#{inspect(app)}) to an ExUnit test"}
        end
      else
        {:ok, igniter}
      end
    end

    defp test_invocation?(source, app) do
      with {:ok, quoted} <-
             source |> Rewrite.Source.get(:content) |> Code.string_to_quoted() do
        {_quoted, found?} =
          Macro.prewalk(quoted, false, fn
            {:test, _, arguments} = node, found? ->
              {node, found? or test_body_invokes_rekindle?(arguments, app)}

            node, found? ->
              {node, found?}
          end)

        found?
      else
        {:error, _error} -> false
      end
    end

    defp test_body_invokes_rekindle?(arguments, app) do
      body =
        case List.last(arguments) do
          options when is_list(options) -> Keyword.get(options, :do)
          _argument -> nil
        end

      {_body, found?} =
        Macro.prewalk(body, false, fn
          {{:., _, [{:__aliases__, _, [:Rekindle, :Test]}, :run!]}, _, call_arguments} = node,
          found? ->
            matches? =
              case call_arguments do
                [^app] -> true
                [^app, _options] -> true
                _arguments -> false
              end

            {node, found? or matches?}

          node, found? ->
            {node, found?}
        end)

      found?
    end

    defp install(igniter, app, endpoint, selection, files, phoenix) do
      igniter
      |> generate_files(selection, files)
      |> install_test(app)
      |> configure(app, selection)
      |> update_setup_aliases(phoenix)
      |> update_precommit_alias()
      |> update_ignores(selection)
      |> PhoenixInstall.install(app, endpoint, selection, phoenix)
    end

    defp install_test(igniter, app) do
      path = "test/rekindle_client_test.exs"
      invocation = "Rekindle.Test.run!(#{inspect(app)})"

      if Igniter.exists?(igniter, path) do
        igniter
      else
        module = app |> Atom.to_string() |> Macro.camelize()

        Igniter.create_new_file(
          igniter,
          path,
          """
          defmodule #{module}.RekindleClientTest do
            use ExUnit.Case, async: false

            @tag :rust
            @tag timeout: :infinity
            test "Rust client" do
              #{invocation}
            end
          end
          """
        )
      end
    end

    defp update_setup_aliases(igniter, nil) do
      TaskAliases.add_alias(igniter, :setup, ["rekindle.setup"], if_exists: :append)
    end

    defp update_setup_aliases(igniter, _phoenix) do
      igniter
      |> TaskAliases.modify_existing_alias(:setup, fn zipper ->
        with {:ok, zipper} <-
               Igniter.Code.List.remove_from_list(
                 zipper,
                 &Igniter.Code.Common.nodes_equal?(&1, "rekindle.setup")
               ),
             {:ok, zipper} <-
               Igniter.Code.List.append_new_to_list(zipper, "assets.setup") do
          {:ok, zipper}
        end
      end)
      |> TaskAliases.add_alias(:"assets.setup", ["rekindle.setup"], if_exists: :append)
    end

    defp update_precommit_alias(igniter) do
      igniter
      |> TaskAliases.modify_existing_alias(:precommit, fn zipper ->
        with {:ok, zipper} <-
               Igniter.Code.List.remove_from_list(
                 zipper,
                 &Common.nodes_equal?(&1, "test")
               ),
             {:ok, zipper} <-
               Igniter.Code.List.remove_from_list(
                 zipper,
                 &Common.nodes_equal?(&1, "rekindle.check")
               ),
             {:ok, zipper} <- Igniter.Code.List.append_new_to_list(zipper, "test"),
             {:ok, zipper} <- Igniter.Code.List.append_new_to_list(zipper, "rekindle.check") do
          {:ok, zipper}
        end
      end)
      |> TaskAliases.add_alias(:precommit, ["test", "rekindle.check"], if_exists: :append)
    end

    defp generate_files(igniter, _selection, files) when map_size(files) == 0, do: igniter

    defp generate_files(igniter, selection, files) do
      {assets, files} = Map.pop(files, :assets, %{})

      files
      |> Enum.sort()
      |> Enum.reduce(igniter, fn {path, contents}, igniter ->
        Igniter.create_new_file(igniter, path, contents)
      end)
      |> Igniter.mkdir(Path.join(selection.client_path, "public"))
      |> copy_assets(assets)
    end

    defp copy_assets(igniter, assets) when map_size(assets) == 0, do: igniter
    defp copy_assets(igniter, _assets), do: Igniter.add_task(igniter, "rekindle.assets")

    defp configure(igniter, app, selection) when not is_map_key(selection, :config) do
      targets = Enum.map(selection.targets, &{&1, []})

      client_path =
        if selection.client_path == Config.default_client_path(),
          do: [],
          else: [client_path: selection.client_path]

      ProjectConfig.configure_new(
        igniter,
        "config.exs",
        app,
        [Rekindle],
        [plugin: selection.plugin] ++ client_path ++ [targets: targets]
      )
    end

    defp configure(igniter, app, selection) do
      existing_targets = Keyword.fetch!(selection.config, :targets)

      targets =
        Enum.map(selection.targets, fn target ->
          {target, Keyword.get(existing_targets, target, [])}
        end)

      ProjectConfig.configure(
        igniter,
        "config.exs",
        app,
        [Rekindle, :targets],
        targets
      )
    end

    defp update_ignores(igniter, selection) do
      entries =
        ["/.rekindle/", "/target/"] ++
          if(:web in selection.targets,
            do: ["/priv/static/rekindle/"],
            else: []
          ) ++
          if(:desktop in selection.targets, do: ["/dist/rekindle/"], else: [])

      Igniter.create_or_update_file(igniter, ".gitignore", "", fn source ->
        content = Rewrite.Source.get(source, :content)
        existing = MapSet.new(String.split(content, "\n"))
        missing = Enum.reject(entries, &MapSet.member?(existing, &1))

        updated =
          case missing do
            [] ->
              content

            missing ->
              separator = if content == "" or String.ends_with?(content, "\n"), do: "", else: "\n"

              IO.iodata_to_binary([
                content,
                separator,
                Enum.intersperse(missing, "\n"),
                "\n"
              ])
          end

        Rewrite.Source.update(source, :content, updated)
      end)
    end
  end
end
