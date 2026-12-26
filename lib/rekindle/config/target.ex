defmodule Rekindle.Config.Target do
  @moduledoc false

  @enforce_keys [:name, :entry, :features, :profiles]
  defstruct [:name, :entry, :package, :binary, :features, :profiles, workers: [], wasm_opt: false]

  @type wasm_opt :: false | [String.t()]

  @type t :: %__MODULE__{
          name: :web | :desktop,
          entry: Path.t(),
          package: String.t() | nil,
          binary: String.t() | nil,
          features: [String.t()],
          profiles: %{dev: String.t(), release: String.t()},
          workers: [Rekindle.Config.Worker.t()],
          wasm_opt: wasm_opt()
        }

  @spec wasm_opt_enabled?(t()) :: boolean()
  def wasm_opt_enabled?(%__MODULE__{wasm_opt: wasm_opt, workers: workers}) do
    is_list(wasm_opt) or Enum.any?(workers, &is_list(&1.wasm_opt))
  end
end
