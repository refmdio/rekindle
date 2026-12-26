defmodule Rekindle.Config.Worker do
  @moduledoc false

  @enforce_keys [:name, :features]
  defstruct [:name, :package, :binary, :features, wasm_opt: false]

  @type t :: %__MODULE__{
          name: String.t(),
          package: String.t() | nil,
          binary: String.t() | nil,
          features: [String.t()],
          wasm_opt: Rekindle.Config.Target.wasm_opt()
        }
end
