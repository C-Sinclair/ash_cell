defmodule AshCell.LeaseRaceTest do
  @moduledoc """
  `AshCell.Lease` against a store that ignores `If-Match`, which is stricter than the
  stores that only fail to apply it atomically under concurrent writes.
  """
  use ExUnit.Case, async: false

  import AshCell.ObjectStoreCase

  alias AshCell.{Lease, ObjectStore}

  @moduletag :object_store

  setup :require_object_store

  setup %{store: store} do
    # Prepended, so the header is gone before the SigV4 step signs the request.
    strip_if_match = fn request ->
      Req.Request.prepend_request_steps(request,
        strip_if_match: &Req.Request.delete_header(&1, "if-match")
      )
    end

    {:ok,
     loose: %{store | req_options: [plugins: [strip_if_match]]},
     cell: unique_cell("lease_race"),
     store: store}
  end

  defp expired(store, cell, owner) do
    {:ok, lease} = Lease.claim(store, cell, owner, ttl_ms: 1_000)
    # Last-Modified and Date count whole seconds, so a lease stays live up to two
    # seconds past its TTL.
    Process.sleep(3_100)
    lease
  end

  defp race(store, cell, racers) do
    1..racers
    |> Task.async_stream(fn n -> {n, Lease.claim(store, cell, "racer-#{n}")} end,
      max_concurrency: racers,
      timeout: 30_000
    )
    |> Enum.map(fn {:ok, result} -> result end)
  end

  defp winners(results), do: for({n, {:ok, _lease}} <- results, do: n)

  test "the store really ignores If-Match", %{store: store, loose: loose, cell: cell} do
    {:ok, etag} = ObjectStore.put(store, "#{cell}/probe", "v1")
    {:ok, _} = ObjectStore.put(store, "#{cell}/probe", "v2")

    assert {:ok, _} = ObjectStore.put(loose, "#{cell}/probe", "v3", if_match: etag)

    assert {:error, :precondition_failed} =
             ObjectStore.put(store, "#{cell}/probe", "v4", if_match: etag)
  end

  test "concurrent takeovers of an expired lease: exactly one wins",
       %{store: store, loose: loose, cell: cell} do
    expired(store, cell, "crashed-node")

    results = race(loose, cell, 10)

    assert [winner] = winners(results)
    assert Lease.holder(store, cell) == {:ok, "racer-#{winner}"}

    for {n, result} <- results, n != winner do
      assert result == {:error, {:held_by, "racer-#{winner}"}}
    end
  end

  test "concurrent takeovers of a released lease: exactly one wins",
       %{store: store, loose: loose, cell: cell} do
    {:ok, lease} = Lease.claim(store, cell, "leaving-node")
    :ok = Lease.release(store, lease)

    assert [_winner] = loose |> race(cell, 10) |> winners()
  end

  test "a displaced owner's renewal fails even when the store lets its write through",
       %{store: store, loose: loose, cell: cell} do
    stale = expired(store, cell, "stalled-node")
    {:ok, successor} = Lease.claim(store, cell, "successor")
    assert successor.generation == stale.generation + 1

    assert Lease.renew(loose, stale) == {:error, {:held_by, "successor"}}
  end

  test "a renewal by the current owner still succeeds", %{store: store, cell: cell} do
    {:ok, lease} = Lease.claim(store, cell, "owner")

    assert {:ok, renewed} = Lease.renew(store, lease)
    assert renewed.generation == lease.generation
  end

  test "a generation reserved by a node that died mid-claim does not block the cell",
       %{store: store, cell: cell} do
    stale = expired(store, cell, "crashed-node")

    {:ok, _} =
      ObjectStore.put(
        store,
        Lease.marker_key(cell, stale.generation + 1),
        Jason.encode!(%{owner: "died-mid-claim", ttl_ms: 1_000})
      )

    Process.sleep(3_100)

    assert {:ok, lease} = Lease.claim(store, cell, "next-node")
    assert lease.generation == stale.generation + 2
  end

  test "a live marker of another owner refuses the claim", %{store: store, cell: cell} do
    stale = expired(store, cell, "crashed-node")

    {:ok, _} =
      ObjectStore.put(
        store,
        Lease.marker_key(cell, stale.generation + 1),
        Jason.encode!(%{owner: "mid-claim", ttl_ms: 60_000})
      )

    assert Lease.claim(store, cell, "next-node") == {:error, {:held_by, "mid-claim"}}
  end
end
