defmodule Rekindle.Config.Worker do
  @moduledoc false

  @enforce_keys [:name, :features]
  defstruct [:name, :package, :binary, :features]

  @type t :: %__MODULE__{
          name: String.t(),
          package: String.t() | nil,
          binary: String.t() | nil,
          features: [String.t()]
        }
end
