defmodule AshCell.Plug.OwnerRoutingTest do
  @moduledoc """
  `AshCell.Plug.OwnerRouting` against a real store: what a request does for each state
  of the tenant's lease, and that a write after the plug ships.
  """
  use ExUnit.Case, async: false

  import AshCell.ObjectStoreCase
  import Plug.Test

  alias AshCell.{Lease, Replicator}
  alias AshCell.Plug.OwnerRouting
  alias AshCell.Test.BoundPatient

  @moduletag :object_store

  setup :require_object_store

  setup %{store: store} do
    dir = Path.join(System.tmp_dir!(), "ash_cell_routing_#{System.unique_integer([:positive])}")

    start_supervised!(
      {AshCell,
       repo: AshCell.TestRepo,
       dir: dir,
       migrations_path: AshCell.TestMigrations.path(:test),
       store: store,
       snapshot: false}
    )

    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, cell: unique_cell("routing")}
  end

  defp request(cell, opts \\ []) do
    opts = Keyword.merge([tenant: fn _conn -> cell end], opts)
    OwnerRouting.call(conn(:get, "/"), OwnerRouting.init(opts))
  end

  defp names(cell), do: BoundPatient.read!(tenant: cell) |> Enum.map(& &1.name) |> Enum.sort()

  test "an unclaimed cell is claimed here and served", %{store: store, cell: cell} do
    conn = request(cell)

    refute conn.halted
    assert %Lease{} = AshCell.Manager.lease(cell)
    assert Lease.holder(store, cell) == {:ok, AshCell.Manager.owner()}
  end

  test "a cell this node holds is served", %{cell: cell} do
    {:ok, lease} = AshCell.claim(cell)

    refute request(cell).halted
    assert AshCell.Manager.lease(cell).generation == lease.generation
  end

  test "a write served after a drain ships and survives the next claim",
       %{store: store, cell: cell} do
    {:ok, _lease} = AshCell.claim(cell)
    BoundPatient.create!("A before the deploy", tenant: cell)
    AshCell.drain()
    AshCell.Manager.unseal()

    refute request(cell).halted
    BoundPatient.create!("B after the deploy", tenant: cell)
    assert {:ok, %{txid: _}} = Replicator.ship(store, cell)

    :ok = AshCell.close(cell)
    {:ok, _lease} = AshCell.claim(cell)
    assert names(cell) == ["A before the deploy", "B after the deploy"]
  end

  test "a cell another node holds is replayed to it on Fly", %{store: store, cell: cell} do
    {:ok, _lease} = Lease.claim(store, cell, "other-node", ttl_ms: 60_000)

    conn = request(cell)

    assert conn.halted
    assert conn.status == 307
    assert Plug.Conn.get_resp_header(conn, "fly-replay") == ["instance=other-node"]
    assert AshCell.Manager.lease(cell) == nil
  end

  test "a cell another node holds is redirected by the callback", %{store: store, cell: cell} do
    {:ok, _lease} = Lease.claim(store, cell, "other-node", ttl_ms: 60_000)

    conn = request(cell, transport: {:redirect, fn _conn, owner -> "https://#{owner}/" end})

    assert conn.status == 307
    assert Plug.Conn.get_resp_header(conn, "location") == ["https://other-node/"]
  end

  test "without a transport, a cell another node holds is a 503 and is not opened here",
       %{store: store, cell: cell} do
    {:ok, _lease} = Lease.claim(store, cell, "other-node", ttl_ms: 60_000)

    conn = request(cell, transport: :none)

    assert conn.halted
    assert conn.status == 503
    assert Plug.Conn.get_resp_header(conn, "retry-after") == ["1"]
    assert AshCell.Manager.lease(cell) == nil
    refute cell in AshCell.resident_cells()
  end

  test "a store that cannot be read is a 503", %{cell: cell} do
    down =
      AshCell.ObjectStore.new(
        endpoint: "http://127.0.0.1:1",
        bucket: "none",
        access_key_id: "x",
        secret_access_key: "y"
      )

    conn = request(cell, store: down)

    assert conn.status == 503
    refute cell in AshCell.resident_cells()
  end

  test "a request with no tenant passes through untouched" do
    conn = OwnerRouting.call(conn(:get, "/"), tenant: fn _conn -> nil end)
    refute conn.halted
  end
end
