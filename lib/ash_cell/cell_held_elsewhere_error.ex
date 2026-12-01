defmodule AshCell.CellHeldElsewhereError do
  @moduledoc """
  Raised when a statement needs a cell whose lease another node holds.

  The statement did not run. Send the request to `owner`, for example with
  `AshCell.Plug.OwnerRouting`, or retry once that node releases the lease.
  """

  defexception [:cell_key, :owner]

  @impl true
  def message(%{cell_key: cell_key, owner: owner}) do
    "cell #{inspect(cell_key)} is held by #{inspect(owner)}; the statement was not run"
  end
end

if Code.ensure_loaded?(Plug.Exception) do
  defimpl Plug.Exception, for: AshCell.CellHeldElsewhereError do
    def status(_), do: 503
    def actions(_), do: []
  end

  defimpl Plug.Exception, for: AshCell.CellUnavailableError do
    def status(_), do: 503
    def actions(_), do: []
  end
end
