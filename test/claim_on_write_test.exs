defmodule AshCell.ClaimOnWriteTest do
  @moduledoc """
  An Ash statement against a cell in a fleet with a store claims the cell's lease
  before it runs, so no write lands in a local file that never ships.
  """
  use ExUnit.Case, async: false

  import AshCell.ObjectStoreCase

  alias AshCell.{Lease, Replicator}
  alias AshCell.Test.BoundPatient

  @moduletag :object_store

  setup :require_object_store

  setup %{store: store} do
    dir =
      Path.join(
        System.tmp_dir!(),
        "ash_cell_claim_on_write_#{System.unique_integer([:positive])}"
      )

    start_supervised!(
      {AshCell,
       repo: AshCell.TestRepo,
       dir: dir,
       migrations_path: AshCell.TestMigrations.path(:test),
       store: store,
       snapshot: false}
    )

    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, cell: unique_cell("claim_on_write")}
  end

  defp names(cell), do: BoundPatient.read!(tenant: cell) |> Enum.map(& &1.name) |> Enum.sort()

  defp raised(fun) do
    fun.()
    flunk("expected the statement to raise")
  rescue
    error -> error
  end

  test "a write after a drain claims the cell, ships, and survives the next claim",
       %{store: store, cell: cell} do
    {:ok, _lease} = AshCell.claim(cell)
    BoundPatient.create!("A before the deploy", tenant: cell)
    AshCell.drain()
    AshCell.Manager.unseal()

    BoundPatient.create!("B after the deploy", tenant: cell)

    assert %Lease{} = AshCell.Manager.lease(cell)
    assert {:ok, %{txid: _}} = Replicator.ship(store, cell)

    :ok = AshCell.close(cell)
    {:ok, _lease} = AshCell.claim(cell)
    assert names(cell) == ["A before the deploy", "B after the deploy"]
  end

  test "a read that opens a cell restores its newest snapshot onto an empty disk",
       %{cell: cell} do
    BoundPatient.create!("shipped before the disk was lost", tenant: cell)
    AshCell.drain()
    AshCell.Manager.unseal()
    File.rm!(AshCell.path_for(cell))

    assert names(cell) == ["shipped before the disk was lost"]
    assert %Lease{} = AshCell.Manager.lease(cell)
  end

  test "concurrent first writes claim once and every write ships", %{store: store, cell: cell} do
    1..10
    |> Enum.map(fn n -> Task.async(fn -> BoundPatient.create!("p#{n}", tenant: cell) end) end)
    |> Task.await_many(30_000)

    assert {:ok, %{txid: _}} = Replicator.ship(store, cell)
    :ok = AshCell.close(cell)
    {:ok, _lease} = AshCell.claim(cell)

    assert length(names(cell)) == 10
  end

  test "a write to a cell another node holds raises and does not open the cell",
       %{store: store, cell: cell} do
    {:ok, _lease} = Lease.claim(store, cell, "other-node", ttl_ms: 60_000)

    error = raised(fn -> BoundPatient.create!("lost", tenant: cell) end)

    assert Exception.message(error) =~ ~s(held by "other-node")
    assert AshCell.Manager.lease(cell) == nil
    refute cell in AshCell.resident_cells()
  end

  test "while sealed, a write to a released cell raises and a read is served", %{cell: cell} do
    BoundPatient.create!("before the drain", tenant: cell)
    AshCell.Manager.seal()
    AshCell.Manager.released(cell, AshCell.Manager.lease(cell).etag)

    error = raised(fn -> BoundPatient.create!("after the release", tenant: cell) end)

    assert Exception.message(error) =~ ":draining"
    assert AshCell.Manager.lease(cell) == nil
    assert names(cell) == ["before the drain"]
  after
    AshCell.Manager.unseal()
  end
end
