defmodule AshCell.Lease do
  @moduledoc """
  Single-writer ownership of a cell, coordinated entirely by the bucket.

  A lease is one object per cell. Taking it from nobody, or from an expired or
  released owner, first creates that tenure's generation marker with
  `If-None-Match`, so two nodes can race and exactly one wins, with no membership
  protocol, no failure detector, no quorum, and no need for the nodes to know that
  the other exists. A renewal checks afterwards that no later generation's marker
  exists. Neither step relies on `If-Match` being atomic, which some stores that
  accept the header do not provide.

  Two other objects sit beside it. The **generation counter** outlives the lease,
  because a lease can be deleted (`release/2` used to, and `AshCell.Branch` still
  does) and a counter derived from the lease body restarted at 1 on every clean handoff — handing two successive owners the same
  generation. A generation that repeats is a fence that does not fence. The
  **txid** a claim records is the durability high-water mark, read once here so
  that nothing on the write path has to read it again; see `AshCell.Replicator`
  for why reading it again would undo the fence.

  ## The lease is not what makes it safe

  Leases expire on a clock, clocks drift, and processes pause, so eventually two
  nodes will both believe they hold one. That is unavoidable and it is *fine*,
  because correctness does not rest here.

  Every durability write is also conditional, keyed by **txid**
  (`AshCell.Replicator`). A fenced writer that has not noticed yet will find its
  next txid already taken and fail, before it has told anybody the write
  succeeded. So:

    * the **conditional write** provides correctness
    * the **lease** provides efficiency, by stopping the fleet from fighting over
      the same cell and rehydrating in a loop

  Being wrong about a lease costs a wasted download. It does not cost data. That
  is the opposite of how a consensus system fails, and it is why clock skew is not
  a correctness concern here.

  It does cost the displaced owner's commits since its last shipment, which were
  acknowledged locally and are refused at the next one.

  ## Expiry is measured on the store's clock

  A lease stores its TTL, not an expiry time. It expires at the `Last-Modified` the
  store set on `lease.json` plus that TTL, and a reader compares that with the
  `Date` on its own GET response, so no node's clock decides it (ADR-35). Both
  headers count whole seconds, so a lease can stay live up to two seconds past its
  TTL, and is never read as expired early. A lease written before `ttl_ms` was
  stored is read from its `expires_at`, by the reader's clock.

  This paragraph was false for as long as durability was keyed by generation, and
  it is worth saying why rather than quietly fixing it. Successive owners never
  share a generation, so their conditional writes addressed different keys and
  never contended: the fenced writer's write succeeded, it acknowledged, and the
  data was superseded. The claim only holds against a namespace every owner
  shares. `test/fencing_test.exs` holds both halves — that txid collides, and that
  generation would not.

  ## What this does not do

  It fences *writes*, not *reads*. A node that has lost its lease but can still
  reach clients will keep serving reads from its now-stale copy until it notices.
  Whether that is acceptable depends on the application.
  """

  # `renewed?` is true when `claim/4` found this owner already holding the lease.
  # It is not stored in the object; it says which branch of `claim/4` ran. Nor is
  # `ttl_ms`, which `AshCell.LeaseRenewer` renews with.
  defstruct [
    :cell_key,
    :owner,
    :etag,
    :expires_at,
    :generation,
    :txid,
    :ttl_ms,
    renewed?: false
  ]

  @default_ttl_ms 30_000

  @doc "The TTL a claim or renewal asks for when given no `:ttl_ms`."
  def default_ttl_ms, do: @default_ttl_ms

  def key(cell_key), do: "cells/#{AshCell.CellKey.encode(cell_key)}/lease.json"

  @doc """
  Where a cell's generation counter lives.

  Separate from the lease, and never deleted, because a lease can be deleted.
  Deriving the next generation from the lease body meant a clean handoff
  found no lease, started again at 1, and handed two successive owners the same
  generation -- a generation that repeats is a fence that does not fence.
  """
  def generation_key(cell_key),
    do: "cells/#{AshCell.CellKey.encode(cell_key)}/generation"

  @doc """
  Where the marker for `generation` of `cell_key` lives.

  Created once, with `If-None-Match`, by the node that takes that generation. The
  marker decides a takeover race, and a later generation's marker tells an earlier
  owner that it has been displaced.
  """
  def marker_key(cell_key, generation),
    do: marker_prefix(cell_key) <> String.pad_leading(Integer.to_string(generation), 9, "0")

  @doc "The prefix every generation marker of `cell_key` is under."
  def marker_prefix(cell_key), do: "cells/#{AshCell.CellKey.encode(cell_key)}/generations/"

  @doc """
  Attempts to take ownership of `cell_key`.

  Returns `{:ok, lease}` if this owner now holds it, or `{:error, {:held_by, owner}}`
  if someone else does and their lease has not expired. The lease's `renewed?` is
  true when this owner already held it, and false when it was taken from nobody or
  from an expired owner.

  Options: `:ttl_ms`, and `:clock`, a zero-arity function returning this node's wall
  clock in milliseconds, for tests that skew it.
  """
  def claim(store, cell_key, owner, opts \\ []) do
    ttl = Keyword.get(opts, :ttl_ms, @default_ttl_ms)
    now = now(opts)

    store
    |> AshCell.ObjectStore.get_object(key(cell_key))
    |> case do
      {:error, :not_found} ->
        # Nobody holds it. If-None-Match means only one racer can create it.
        take(store, cell_key, owner, now + ttl, 0, if_none_match: true, ttl_ms: ttl)

      {:ok, %{body: body, etag: etag} = object} ->
        held = Jason.decode!(body)

        cond do
          held["owner"] == owner ->
            # A renewal keeps its generation. Its txid comes from the store, because
            # shipping never rewrites the lease body: the body's txid is the one from
            # the original claim, and adopting it reuses txids this owner already
            # wrote. Reading the mark here does not undo the fence (ADR-08), since
            # the write fails, or the marker check after it does, if anybody else
            # has held the lease since.
            with {:ok, txid} <- AshCell.Replicator.latest_txid(store, cell_key),
                 {:ok, lease} <-
                   write(store, cell_key, owner, now + ttl, held["generation"], txid,
                     if_match: etag,
                     ttl_ms: ttl
                   ),
                 :ok <- still_latest(store, lease) do
              {:ok, %{lease | renewed?: true}}
            end

          # Released (ADR-32). Taken as an expired lease is.
          is_nil(held["owner"]) ->
            take(store, cell_key, owner, now + ttl, held["generation"] || 0,
              if_match: etag,
              ttl_ms: ttl
            )

          live?(held, object, now) ->
            {:error, {:held_by, held["owner"]}}

          true ->
            # Expired. The generation marker means only one racer can take it over.
            take(store, cell_key, owner, now + ttl, held["generation"] || 0,
              if_match: etag,
              ttl_ms: ttl
            )
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Taking a cell from somebody else -- or from nobody -- means reserving a fresh
  # generation and learning where the durability log has got to.
  #
  # The generation marker decides the race, with If-None-Match, which a store
  # enforces atomically even where If-Match is a check followed by a separate write.
  # A racer that loses the marker has lost the cell. The lease write that follows
  # still carries its condition, and a winner whose lease write is refused gives
  # its generation back. The counter is bumped after winning.
  defp take(store, cell_key, owner, expires_at, held_generation, opts) do
    ttl = Keyword.fetch!(opts, :ttl_ms)

    # The txid read must succeed before the lease is written. A claim that cannot
    # learn where the durability log has got to must not be granted: the
    # alternative is a new owner that starts reclaiming txids its predecessors
    # already used.
    with {:ok, counter} <- read_counter(store, cell_key),
         {:ok, generation} <-
           reserve(store, cell_key, owner, max(counter, held_generation) + 1, ttl, 3),
         {:ok, txid} <-
           AshCell.Replicator.latest_txid(store, cell_key)
           |> or_unreserve(store, cell_key, generation),
         {:ok, lease} <-
           write(store, cell_key, owner, expires_at, generation, txid, opts)
           |> or_unreserve(store, cell_key, generation) do
      AshCell.ObjectStore.put(store, generation_key(cell_key), Integer.to_string(generation))
      {:ok, lease}
    end
  end

  # A counter that outlives the lease, so generations are monotonic across
  # ownership changes even when nobody wrote in between. It is a hint: the marker is
  # what a generation is reserved by, and `reserve/6` moves past a stale counter.
  defp read_counter(store, cell_key) do
    case AshCell.ObjectStore.get(store, generation_key(cell_key)) do
      {:ok, body, _etag} -> {:ok, String.to_integer(String.trim(body))}
      # No counter yet is the first claim, not a failure.
      {:error, :not_found} -> {:ok, 0}
      # Anything else must not be read as "start again at 1", which would hand a
      # generation back out and unfence whoever still holds it.
      other -> other
    end
  end

  # A marker this owner already holds is a retry of its own claim. A marker older
  # than its TTL was left by a node that reserved the generation and never finished
  # the claim, so the next generation is tried. A live marker of another owner is a
  # racer that won.
  defp reserve(_store, _cell_key, _owner, _generation, _ttl, 0),
    do: {:error, :generation_contended}

  defp reserve(store, cell_key, owner, generation, ttl, attempts) do
    marker = Jason.encode!(%{owner: owner, ttl_ms: ttl})

    case AshCell.ObjectStore.put(store, marker_key(cell_key, generation), marker,
           if_none_match: true
         ) do
      {:ok, _etag} ->
        {:ok, generation}

      {:error, :precondition_failed} ->
        case AshCell.ObjectStore.get_object(store, marker_key(cell_key, generation)) do
          {:ok, %{body: body} = object} ->
            held = Jason.decode!(body)

            cond do
              held["owner"] == owner -> {:ok, generation}
              live?(held, object, nil) -> {:error, {:held_by, held["owner"]}}
              true -> reserve(store, cell_key, owner, generation + 1, ttl, attempts - 1)
            end

          {:error, :not_found} ->
            reserve(store, cell_key, owner, generation, ttl, attempts - 1)

          other ->
            other
        end

      other ->
        other
    end
  end

  defp or_unreserve({:ok, _} = ok, _store, _cell_key, _generation), do: ok

  defp or_unreserve(error, store, cell_key, generation) do
    AshCell.ObjectStore.delete(store, marker_key(cell_key, generation))
    error
  end

  # A later generation's marker means another node has taken the cell, even when
  # the store let this owner's conditional write through.
  defp still_latest(store, %__MODULE__{} = lease) do
    case AshCell.ObjectStore.get(store, marker_key(lease.cell_key, lease.generation + 1)) do
      {:error, :not_found} ->
        :ok

      {:ok, body, _etag} ->
        {:error, {:held_by, Jason.decode!(body)["owner"]}}

      other ->
        other
    end
  end

  @doc """
  Extends a lease this owner already holds. Fails with `{:error, {:held_by, owner}}`
  or `{:error, :precondition_failed}` if it was taken.
  """
  def renew(store, %__MODULE__{} = lease, opts \\ []) do
    ttl = Keyword.get(opts, :ttl_ms, @default_ttl_ms)
    expires = now(opts) + ttl

    with {:ok, renewed} <-
           write(store, lease.cell_key, lease.owner, expires, lease.generation, lease.txid,
             if_match: lease.etag,
             ttl_ms: ttl
           ),
         :ok <- still_latest(store, renewed) do
      {:ok, renewed}
    end
  end

  # Measured on the store's clock: the lease's Last-Modified plus its TTL, against
  # the Date on this read's own response (ADR-35). Both are whole seconds, so the
  # lease stays live a second longer rather than expiring early. A lease written
  # before `ttl_ms` was stored carries only the writer's `expires_at`, which is
  # compared with this node's clock as it was then.
  defp live?(%{"ttl_ms" => ttl}, %{last_modified: modified, date: date}, _now)
       when is_integer(ttl) and is_integer(modified) and is_integer(date),
       do: date < modified + ttl + 1_000

  defp live?(%{"ttl_ms" => ttl}, _object, _now) when is_integer(ttl),
    do: raise(ArgumentError, "the object store sent no Last-Modified or Date header")

  defp live?(held, _object, now), do: held["expires_at"] > now

  # `:clock` stands in for this node's wall clock, so a test can skew it.
  defp now(opts), do: Keyword.get(opts, :clock, fn -> System.system_time(:millisecond) end).()

  @doc """
  Releases a lease so another node can take it without waiting for expiry.

  Returns `{:error, :precondition_failed}` when the lease has changed since
  `lease` was read, which means another owner holds it and it was left alone.
  """
  def release(store, %__MODULE__{} = lease) do
    # A conditional PUT of an expired lease with no owner, not a DELETE: MinIO
    # ignores If-Match on DELETE (ADR-32), and an unconditional delete let a
    # displaced owner remove its successor's lease.
    body =
      Jason.encode!(%{
        owner: nil,
        ttl_ms: 0,
        expires_at: 0,
        generation: lease.generation,
        txid: lease.txid
      })

    case AshCell.ObjectStore.put(store, key(lease.cell_key), body, if_match: lease.etag) do
      {:ok, _etag} -> :ok
      other -> other
    end
  end

  @doc "Who holds this lease right now, if anyone."
  def holder(store, cell_key, opts \\ []) do
    case AshCell.ObjectStore.get_object(store, key(cell_key)) do
      {:ok, %{body: body} = object} ->
        held = Jason.decode!(body)

        cond do
          is_nil(held["owner"]) -> {:ok, nil}
          live?(held, object, now(opts)) -> {:ok, held["owner"]}
          true -> {:ok, :expired}
        end

      {:error, :not_found} ->
        {:ok, nil}

      other ->
        other
    end
  end

  # `expires_at` is the writer's clock, and is written only for readers from before
  # `ttl_ms` was stored. This version reads `ttl_ms`.
  defp write(store, cell_key, owner, expires_at, generation, txid, opts) do
    ttl = Keyword.fetch!(opts, :ttl_ms)

    body =
      Jason.encode!(%{
        owner: owner,
        ttl_ms: ttl,
        expires_at: expires_at,
        generation: generation,
        txid: txid
      })

    case AshCell.ObjectStore.put(store, key(cell_key), body, opts) do
      {:ok, etag} ->
        {:ok,
         %__MODULE__{
           cell_key: cell_key,
           owner: owner,
           etag: etag,
           expires_at: expires_at,
           generation: generation,
           txid: txid,
           ttl_ms: ttl
         }}

      {:error, :precondition_failed} ->
        # Lost the race. Report who won rather than the raw failure.
        case holder(store, cell_key) do
          {:ok, other} when is_binary(other) -> {:error, {:held_by, other}}
          _ -> {:error, :precondition_failed}
        end

      other ->
        other
    end
  end
end
