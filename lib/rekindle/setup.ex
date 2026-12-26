defmodule Rekindle.Setup do
  @moduledoc false

  alias Rekindle.Config
  alias Rekindle.Toolchain
  alias Rekindle.Toolchain.Check

  @spec run(atom(), :enabled | :all | :web | :desktop, keyword()) ::
          {:ok, [Check.t()]} | {:error, [Check.t()]}
  def run(otp_app, selection \\ :enabled, options \\ []) do
    with {:ok, project} <- Config.load(otp_app, options),
         {:ok, targets} <- select_targets(project, selection) do
      prepare(project, targets, Keyword.put(options, :cd, project.root))
    else
      {:error, error} -> {:error, [failed(:configuration, Exception.message(error))]}
    end
  end

  defp select_targets(project, :enabled), do: {:ok, project.targets |> Map.keys() |> Enum.sort()}
  defp select_targets(_project, :all), do: {:ok, [:web, :desktop]}
  defp select_targets(_project, target) when target in [:web, :desktop], do: {:ok, [target]}

  defp select_targets(_project, target),
    do: {:error, ArgumentError.exception("unknown setup target: #{inspect(target)}")}

  defp prepare(project, targets, options) do
    case executables(options) do
      {:ok, checks} ->
        case prepare_rust_targets(targets, options) do
          {:ok, target_checks} ->
            case prepare_web_tools(project, targets, options) do
              {:ok, wasm_checks} -> {:ok, checks ++ target_checks ++ wasm_checks}
              {:error, wasm_checks} -> {:error, checks ++ target_checks ++ wasm_checks}
            end

          {:error, target_checks} ->
            {:error, checks ++ target_checks}
        end

      {:error, checks} ->
        {:error, checks}
    end
  end

  defp executables(options) do
    rustup = Toolchain.rustup_path(options)

    checks = [
      cargo_check(options),
      executable_check(:rustup, rustup)
    ]

    if Enum.all?(checks, &(&1.status == :ok)), do: {:ok, checks}, else: {:error, checks}
  end

  defp executable_check(name, path) do
    if Path.type(path) == :absolute and File.regular?(path) do
      passed(name, "#{name} found at #{path}")
    else
      failed(name, "#{name} executable was not found")
    end
  end

  defp cargo_check(options) do
    case Toolchain.cargo_version(options) do
      {:ok, version} ->
        passed(:cargo, "cargo #{version} found at #{Toolchain.cargo_path(options)}")

      {:error, error} ->
        failed(:cargo, Exception.message(error))
    end
  end

  defp prepare_rust_targets(targets, options) do
    case Toolchain.installed_rust_targets(options) do
      {:ok, installed} ->
        Enum.reduce_while(targets, {:ok, []}, fn target, {:ok, checks} ->
          prepare_rust_target(target, installed, checks, options)
        end)

      {:error, error} ->
        {:error, [failed(:rust_targets, Exception.message(error))]}
    end
  end

  defp prepare_rust_target(target, installed, checks, options) do
    with {:ok, triple} <- Toolchain.target(target, options) do
      if triple in installed do
        {:cont, {:ok, checks ++ [passed(:"rust_#{target}", "#{triple} is installed")]}}
      else
        case install_and_verify_rust_target(triple, options) do
          :ok ->
            {:cont,
             {:ok, checks ++ [changed(:"rust_#{target}", "installed Rust target #{triple}")]}}

          {:error, error} ->
            {:halt, {:error, checks ++ [failed(:"rust_#{target}", Exception.message(error))]}}
        end
      end
    else
      {:error, error} ->
        {:halt, {:error, checks ++ [failed(:"rust_#{target}", Exception.message(error))]}}
    end
  end

  defp install_and_verify_rust_target(triple, options) do
    with :ok <- Toolchain.install_rust_target(triple, options),
         {:ok, installed} <- Toolchain.installed_rust_targets(options),
         true <- triple in installed do
      :ok
    else
      false ->
        {:error,
         Toolchain.Error.new(
           :rust_target_verification_failed,
           "rustup completed but #{triple} is still missing"
         )}

      {:error, error} ->
        {:error, error}
    end
  end

  defp prepare_web_tools(project, targets, options) do
    if :web in targets do
      case prepare_wasm_bindgen(options) do
        {:ok, bindgen_checks} ->
          if Config.web_uses_wasm_opt?(project) do
            case prepare_wasm_opt(options) do
              {:ok, opt_checks} -> {:ok, bindgen_checks ++ opt_checks}
              {:error, opt_checks} -> {:error, bindgen_checks ++ opt_checks}
            end
          else
            {:ok, bindgen_checks}
          end

        {:error, bindgen_checks} ->
          {:error, bindgen_checks}
      end
    else
      {:ok, []}
    end
  end

  defp prepare_wasm_bindgen(options) do
    version = Toolchain.wasm_bindgen_version()

    case Toolchain.resolve_wasm_bindgen(version, options) do
      {:ok, path} ->
        {:ok, [passed(:wasm_bindgen, "wasm-bindgen #{version} found at #{path}")]}

      {:error, _missing} ->
        case Toolchain.install_wasm_bindgen(version, options) do
          {:ok, path} ->
            {:ok, [changed(:wasm_bindgen, "installed wasm-bindgen #{version} at #{path}")]}

          {:error, error} ->
            {:error, [failed(:wasm_bindgen, Exception.message(error))]}
        end
    end
  end

  defp prepare_wasm_opt(options) do
    version = Toolchain.wasm_opt_version()

    case Toolchain.resolve_wasm_opt(version, options) do
      {:ok, path} ->
        {:ok, [passed(:wasm_opt, "wasm-opt #{version} found at #{path}")]}

      {:error, _missing} ->
        case Toolchain.install_wasm_opt(version, options) do
          {:ok, path} ->
            {:ok, [changed(:wasm_opt, "installed wasm-opt #{version} at #{path}")]}

          {:error, error} ->
            {:error, [failed(:wasm_opt, Exception.message(error))]}
        end
    end
  end

  defp passed(name, message), do: %Check{name: name, status: :ok, message: message}
  defp changed(name, message), do: %Check{name: name, status: :changed, message: message}
  defp failed(name, message), do: %Check{name: name, status: :error, message: message}
end
