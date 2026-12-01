defmodule AshCell do
  @moduledoc """
  Database-per-tenant SQLite for Ash.

  Each tenant is a *cell*: one SQLite file, optionally encrypted with that tenant's
  own key, owned by one process, with compute routed to the data rather than the
  reverse.

  ## The handle is the tenant id, not a pid

  Ecto binds a repo *instance* per process, and `c:Ecto.Repo.put_dynamic_repo/1`
  accepts only an atom or a pid — via-tuples are rejected by its guard, and
  `Ecto.Repo.Registry.lookup/1` resolves an atom through `GenServer.whereis/1`.
  Neither is a good handle to pass around:

    * a **pid** is unstable across cell restarts and cannot be serialised into a
      job payload
    * an **atom name** is stable and serialisable, but atoms are never garbage
      collected, so minting one per tenant leaks the atom table

  So the portable handle is the **tenant id itself**. `AshCell.Registry` resolves
  it to a live cell, starting one if needed, and the pid never leaves `bind/1`.
  That is what makes this work from any context — a controller, a LiveView, a
  `Task`, or an Oban job on a different node — with nothing inherited.

      AshCell.with_tenant("acme", fn ->
        MyApp.Patient |> Ash.read!(tenant: "acme")
      end)

  ## Binding is ambient, so bind explicitly

  Because Ecto's binding lives in the process dictionary, it does **not** survive
  `Task.async`, `Ash.load` fan-out, or a job boundary. Every entry point must bind
  for itself. Nothing should ever rely on inheriting a binding, and
  `assert_bound!/0` exists to make that a loud failure rather than a quiet one.
  """

  # The cell an explicit bind counted, so `restore/1` releases the count it took.
  # Not what `bound_cell/0` answers with: the data layer binds a cell for each
  # statement without telling AshCell, so that is read off Ecto's binding instead.
  @counted_cell {__MODULE__, :counted_cell}

  @doc false
  def child_spec(opts) do
    if Keyword.has_key?(opts, :migrator) do
      raise ArgumentError, """
      the `:migrator` option is gone. Cells are migrated from Ecto migration files:
      pass `migrations_path:`, a directory of `<version>_<name>.exs` files, each an
      `Ecto.Migration`. See `AshCell.Migrations` for how a cell migrated by
      `AshCell.Migrator` carries its version over.
      """
    end

    %{id: __MODULE__, type: :supervisor, start: {AshCell.Supervisor, :start_link, [opts]}}
  end

  @doc """
  Binds the calling process to `tenant`'s database, starting the cell if needed.

  Returns the previous binding so it can be restored. Prefer `with_tenant/2`
  unless you genuinely need to hold a binding across calls — for example inside a
  GenServer that only ever serves one tenant.
  """
  @spec bind(term()) :: {:ok, term()} | {:error, term()}
  def bind(tenant), do: bind_key(AshCell.CellKey.resolve(tenant), 1)

  @doc """
  Binds to a cell by its key, skipping resolution.

  For code that already holds a cell key rather than a tenant — replication, the
  drain, operational tooling. Resolving an already-resolved key is a no-op under
  the default resolver and wrong under any other: a resolver that maps
  `{"acme", date}` to `"acme:2026-08"` has no sensible answer for `"acme:2026-08"`
  as an input, and may not fail loudly when asked.
  """
  @spec bind_cell(term()) :: {:ok, term()} | {:error, term()}
  def bind_cell(cell_key), do: bind_key(cell_key, 1)

  defp bind_key(cell_key, attempts_left) do
    with {:ok, repo_pid} <- repo_for_cell(cell_key, attempts_left),
         :ok <- AshCell.Registry.bound(cell_key) do
      repo = repo()
      previous = {repo.get_dynamic_repo(), Process.get(@counted_cell)}

      repo.put_dynamic_repo(repo_pid)
      Process.put(@counted_cell, cell_key)

      {:ok, previous}
    else
      # The cell began closing between the check and the count. Retry against
      # whatever replaces it.
      :closing when attempts_left > 0 ->
        bind_key(cell_key, attempts_left - 1)

      :closing ->
        {:error, :cell_closing}

      other ->
        other
    end
  end

  @doc false
  # The repo instance of `cell_key`, starting the cell if it is not resident. What
  # `AshCell.Binder` hands the data layer, which binds it for one statement itself.
  def repo_for_cell(cell_key), do: repo_for_cell(cell_key, 1)

  # A cell can die between being looked up and being asked for its repo pid --
  # evicted for inactivity, closed by a drain, or restarted after a crash. The
  # window is small and entirely normal, so a caller should not see an exit from
  # a GenServer it never knew about: resolve again and try once more.
  defp repo_for_cell(cell_key, attempts_left) do
    with :ok <- await_not_closing(cell_key),
         {:ok, cell} <- AshCell.Manager.ensure_started(cell_key),
         {:ok, repo_pid} <- fetch_repo_pid(cell) do
      AshCell.Cell.note_query(cell)
      {:ok, repo_pid}
    else
      {:error, :cell_died} when attempts_left > 0 ->
        repo_for_cell(cell_key, attempts_left - 1)

      {:error, :cell_died} ->
        {:error, :cell_unavailable}

      other ->
        other
    end
  end

  # Bounded, because a close that never completes must surface as an error rather
  # than blocking a request forever.
  defp await_not_closing(cell_key, attempts \\ 100) do
    cond do
      not AshCell.Registry.closing?(cell_key) -> :ok
      attempts == 0 -> {:error, :cell_closing}
      true -> Process.sleep(10) && await_not_closing(cell_key, attempts - 1)
    end
  end

  defp fetch_repo_pid(cell) do
    {:ok, AshCell.Cell.repo_pid(cell)}
  catch
    :exit, _ -> {:error, :cell_died}
  end

  @doc "Restores a binding returned by `bind/1`."
  @spec restore({term(), term()}) :: :ok
  def restore({dynamic_repo, counted}) do
    # Release the binding this process currently holds before adopting the
    # previous one, so a nested with_tenant/2 decrements the inner tenant rather
    # than leaking a count that would make it look permanently busy to a drain.
    case Process.get(@counted_cell) do
      nil -> :ok
      current -> AshCell.Registry.unbound(current)
    end

    repo().put_dynamic_repo(dynamic_repo)

    case counted do
      nil -> Process.delete(@counted_cell)
      other -> Process.put(@counted_cell, other)
    end

    :ok
  end

  @doc """
  Binds `tenant` for a long-lived process and registers it as a holder.

  For processes that outlive a single unit of work — a LiveView, a per-tenant
  GenServer, a channel. Unlike `with_tenant/2` there is no matching release: the
  hold is cleaned up when the process dies, which is the only signal that reliably
  arrives when a browser tab closes.

  Call it before each piece of work rather than once at startup. The binding is a
  repo pid and the process outlives it: a cell that is evicted, restarted, or
  drained comes back as a new instance, and a binding taken once at startup then
  points at a dead one.
  """
  @spec bind_held(term()) :: :ok | {:error, term()}
  def bind_held(tenant) do
    cell_key = AshCell.CellKey.resolve(tenant)

    with {:ok, cell} <- AshCell.Manager.ensure_started(cell_key) do
      repo = repo()
      repo.put_dynamic_repo(AshCell.Cell.repo_pid(cell))
      AshCell.Holders.hold(cell_key)
      :ok
    end
  end

  @doc "Releases a hold taken with `bind_held/1`."
  @spec release_held(term()) :: :ok
  def release_held(tenant) do
    AshCell.Holders.release(AshCell.CellKey.resolve(tenant))
    repo().put_dynamic_repo(repo())
    :ok
  end

  @doc "Clears any tenant binding on this process."
  @spec unbind() :: :ok
  def unbind, do: restore({repo(), nil})

  @doc """
  Runs `fun` with the process bound to `tenant`'s database.

  Restores the previous binding afterwards, so nesting and re-entry are safe.
  """
  @spec with_tenant(term(), (-> result)) :: result when result: var
  def with_tenant(tenant, fun) when is_function(fun, 0) do
    with_bound(bind(tenant), fun)
  end

  @doc """
  Runs `fun` with the process bound to `cell_key`, skipping resolution.

  The cell-key counterpart of `with_tenant/2`. See `bind_cell/1`.
  """
  @spec with_cell(term(), (-> result)) :: result when result: var
  def with_cell(cell_key, fun) when is_function(fun, 0) do
    with_bound(bind_cell(cell_key), fun)
  end

  defp with_bound({:ok, previous}, fun) do
    try do
      fun.()
    after
      restore(previous)
    end
  end

  # `bind/1` documents its error tuples, and every one of them used to arrive here
  # as a FunctionClauseError naming `with_bound/2` -- a private function the caller
  # has never heard of, with the real reason buried in the argument list. Returning
  # the tuple is not enough either: `with_tenant/2` is expected to run `fun` and
  # give back its value, so a caller who ignores the return would carry on with an
  # unbound process and write into whichever cell happened to be bound already.
  # Raise, with the reason in the message.
  defp with_bound({:error, reason}, _fun) do
    raise ArgumentError, """
    could not bind the cell: #{inspect(reason)}

    The process is not bound, so no work was run. Call `AshCell.bind/1` directly if
    you want to handle this rather than raise -- it returns the same reason as a
    tuple.
    """
  end

  @doc """
  Runs `fun` inside a single transaction on `tenant`'s cell.

  Each Ash action already transacts on its own once a resource has
  `AshCell.Resource`, so this is for making *several* of them atomic together:

      AshCell.transaction("acme", fn ->
        {:ok, patient} = MyApp.Patient.create("Ada", tenant: "acme")
        {:ok, _} = MyApp.Visit.create(patient.id, tenant: "acme")
      end)

  Actions inside join this transaction rather than opening their own — Ash checks
  `c:Ash.DataLayer.in_transaction?/1` first and skips resources already in one.
  Returns `{:ok, result}` or `{:error, reason}`, like `c:Ecto.Repo.transaction/2`.
  Call `rollback/1` to abort.

  Opened as `BEGIN IMMEDIATE`, so the write lock is taken up front. A deferred
  transaction that reads and then writes has to upgrade its lock, and SQLite
  cannot make an upgrade wait — it fails immediately, regardless of
  `busy_timeout`.

  ## One cell per transaction

  A transaction lives on one connection and a cell is one file, so this cannot
  span tenants. SQLite can commit across `ATTACH`ed databases, but not when they
  are in WAL mode — and cells are, because replication needs the WAL. Nesting a
  different tenant raises rather than silently giving you two independent commits.
  """
  @spec transaction(term(), (-> result)) :: {:ok, result} | {:error, term()} when result: var
  def transaction(tenant, fun) when is_function(fun, 0) do
    assert_same_cell!(AshCell.CellKey.resolve(tenant))

    # Bracketed for `AshCell.ReadCache` here rather than in `AshCell.Binder`,
    # because this transaction is opened *below* the data layer: the binder sees
    # each statement inside it as its own write and would end its bracket at the
    # last statement rather than at the commit. That gap is enough for a reader to
    # publish a projection built from the uncommitted state and have it survive.
    AshCell.ReadCache.writing(AshCell.CellKey.resolve(tenant), fn ->
      deferring_notifications(fn ->
        with_tenant(tenant, fn -> repo().transaction(fun, mode: :immediate) end)
      end)
    end)
  end

  # Compared as cell keys rather than as tenants, which is what makes this correct
  # under a resolver that is not the identity. Two tenants that resolve to one
  # cell -- adjacent dates in one monthly window, say -- are one connection and one
  # transaction, and refusing that would be wrong. Two tenants that resolve to two
  # cells are refused however similar they look.
  defp assert_same_cell!(cell_key) do
    current = bound_cell()

    if current && current != cell_key && in_transaction?() do
      raise ArgumentError, """
      cannot open a transaction on cell #{inspect(cell_key)} while one is open on \
      #{inspect(current)}.

      Each cell is a separate SQLite file with its own connection, so these \
      would be two independent transactions: the inner one would commit on its \
      own and survive a rollback of the outer. Finish one before opening the \
      other, and if the work genuinely spans cells, make that ordering explicit \
      rather than implicit in a nesting.
      """
    end

    :ok
  end

  # Mirrors what `Ash.transaction/3` does around a transaction it opens itself.
  # Ash defers notifications while one is open and expects whoever opened it to
  # flush them on commit; without this they are built, never sent, and Ash warns
  # about having missed them. `Ash.transaction/3` cannot just be delegated to,
  # because it opens its transaction through a resource's data layer, and this
  # function has a tenant and no resource.
  defp deferring_notifications(fun) do
    started? = !Process.put(:ash_started_transaction?, true)
    outer = Process.delete(:ash_notifications)

    try do
      fun.() |> tap(&flush_or_discard(&1, started?))
    after
      if started?, do: Process.delete(:ash_started_transaction?)
      if outer, do: Process.put(:ash_notifications, outer)
    end
  end

  defp flush_or_discard({:ok, _committed}, true), do: flush_notifications()
  defp flush_or_discard({:ok, _committed}, false), do: :ok

  # Rolled back, so the notifications describe writes that did not happen.
  defp flush_or_discard({:error, _rolled_back}, _started?), do: Process.delete(:ash_notifications)

  defp flush_notifications do
    # Ash queues each action's notifications as a nested list onto the last.
    (Process.delete(:ash_notifications) || [])
    |> List.flatten()
    |> Ash.Notifier.notify()
  end

  @doc """
  Aborts the transaction opened by `transaction/2`, which returns `{:error, term}`.
  """
  @spec rollback(term()) :: no_return()
  def rollback(term), do: repo().rollback(term)

  @doc """
  Whether this process is inside a transaction on the cell it is bound to.

  False when nothing is bound: a repo reached only through `put_dynamic_repo/1` is
  never started under its module name, and asking Ecto about it would raise
  rather than answer.
  """
  @spec in_transaction?() :: boolean()
  def in_transaction? do
    repo = repo()

    case repo.get_dynamic_repo() do
      pid when is_pid(pid) -> repo.in_transaction?()
      _unbound -> false
    end
  end

  @doc """
  The key of the cell bound to this process, or `nil`.

  This is the *cell key*, not the tenant it was resolved from. Under a resolver
  that maps several tenants to one cell — a time window, a workload split — the
  tenant is not recoverable from here, and the cell key is the thing every caller
  actually wants to compare.

  Derived from the repo instance Ecto has bound in this process, so it answers for
  a binding the data layer made for one statement — inside an action's
  transaction, say — as well as for one made by `with_tenant/2`. A binding to a
  cell that has since stopped answers `nil`: its instance is gone, and so is any
  statement that would have run on it.
  """
  @spec bound_cell() :: term() | nil
  def bound_cell do
    case repo().get_dynamic_repo() do
      pid when is_pid(pid) -> AshCell.Registry.cell_for_repo(pid)
      _unbound -> nil
    end
  end

  @doc """
  Raises unless this process is bound to a tenant.

  Use at the top of anything that will run tenanted queries but did not itself
  establish the binding — a background job, a spawned task, a consumer. Without
  it, an unbound query fails deep inside Ecto with a message about the repo not
  being started, which is technically fail-closed but tells you nothing about why.
  """
  @spec assert_bound!() :: term()
  def assert_bound! do
    case bound_cell() do
      nil ->
        raise ArgumentError, """
        no AshCell tenant is bound to this process.

        The binding lives in the process dictionary and does not cross process
        boundaries, so a Task, an Oban job, or a spawned consumer starts unbound.
        Wrap the work:

            AshCell.with_tenant(tenant_id, fn -> ... end)
        """

      tenant ->
        tenant
    end
  end

  @doc """
  Folds the tenant's write-ahead log into its main database file.

  In WAL mode a committed row lives in `<db>-wal` until a checkpoint moves it, so
  the `.db` file on its own is not the whole database. Anything that inspects,
  copies, or ships the file — replication, export, or proving on-disk contents —
  must checkpoint first or it will silently miss recent writes.
  """
  def checkpoint(tenant), do: checkpoint_cell(AshCell.CellKey.resolve(tenant))

  @doc """
  Checkpoints a cell by its key, skipping resolution. See `bind_cell/1`.

  `TRUNCATE` rather than `PASSIVE` so the WAL file returns to zero bytes. That is
  what `AshCell.SnapshotPolicy` reads to decide whether anything is unshipped: a
  passive checkpoint leaves the file at its high-water mark, so a cell nobody wrote
  to would look permanently dirty and ship on every tick, forever.
  """
  def checkpoint_cell(cell_key) do
    with_cell(cell_key, fn ->
      {:ok, pid} = AshCell.Manager.ensure_started(cell_key)
      repo_pid = AshCell.Cell.repo_pid(pid)
      Ecto.Adapters.SQL.query!(repo_pid, "PRAGMA wal_checkpoint(TRUNCATE)", [])
      :ok
    end)
  end

  @doc "Closes a tenant's cell, leaving its database on disk."
  defdelegate close(tenant), to: AshCell.Manager

  @doc "Closes a tenant's cell and deletes its database files."
  defdelegate delete(tenant), to: AshCell.Manager

  @doc "Absolute path of a tenant's database file."
  defdelegate path_for(tenant), to: AshCell.Manager

  @doc """
  Migrates every resident cell in place to the newest migration on disk.

  The caller owns the order: deliver the migration files, call this, and load the
  new code only once the report's `failed` is empty. That works only for an additive
  (expand/contract) migration, because one module version serves every cell at
  once. See `AshCell.Manager.upgrade/1`.
  """
  defdelegate upgrade(opts \\ []), to: AshCell.Manager

  @doc "Recompiles the migration list, so cells opened from now on use it."
  defdelegate reload_migrations(), to: AshCell.Manager

  @doc "Tenants with a resident (open) cell right now."
  defdelegate resident_cells(), to: AshCell.Registry

  @doc """
  Takes ownership of a tenant's cell on this node and opens it.

  Claims the lease, restores the newest snapshot over whatever is on local disk,
  records the lease with the manager, then activates the cell. An Ash statement
  that writes to a cell, or opens it, calls this through `claim_unless_held/1`, so
  calling it directly is for taking a cell ahead of its first request.

  A node whose lease the store still holds only renews it, and keeps its local
  file, which may have writes that have not shipped yet. It restores only if that
  file is missing.

  Returns `{:ok, lease}`, or `{:error, {:held_by, owner}}` while another node's
  lease is live. `opts` are passed to `AshCell.Lease.claim/4`.

  `AshCell.LeaseRenewer` renews the lease while the cell is open, and fences the cell
  if a renewal finds another owner.
  """
  @spec claim(term(), keyword()) :: {:ok, %AshCell.Lease{}} | {:error, term()}
  def claim(tenant, opts \\ []) do
    cell_key = AshCell.CellKey.resolve(tenant)
    store = require_store!(cell_key)
    owner = AshCell.Manager.owner()

    with {:ok, lease} <- claim_lease(store, cell_key, owner, opts),
         :ok <- leave_read_only(cell_key),
         :ok <- maybe_restore(store, cell_key, lease),
         # After the restore, because restoring closes the cell and closing forgets
         # its lease.
         :ok <- AshCell.Manager.put_lease(cell_key, lease),
         {:ok, _cell} <- AshCell.Manager.ensure_started(cell_key) do
      {:ok, lease}
    end
  end

  @doc """
  Claims `tenant`'s cell unless this node already holds its lease.

  What a write does before it reaches a cell it has no lease for. Concurrent callers
  on one node wait for one claim instead of each taking the lease and restoring over
  the others' writes. Returns what `claim/2` returns, or `{:ok, lease}` for the lease
  already held.
  """
  @spec claim_unless_held(term()) :: {:ok, %AshCell.Lease{}} | {:error, term()}
  def claim_unless_held(tenant) do
    cell_key = AshCell.CellKey.resolve(tenant)

    :global.trans(
      {{__MODULE__, :claim, cell_key}, self()},
      fn ->
        case AshCell.Manager.lease(cell_key) do
          nil -> claim(tenant)
          lease -> {:ok, lease}
        end
      end,
      [node()]
    )
  end

  # A cell left open read-only would keep refusing writes under the lease, since a
  # resident cell keeps the mode it opened with.
  defp leave_read_only(cell_key) do
    if AshCell.Manager.set_read_only(cell_key, false),
      do: AshCell.Manager.close(cell_key, await_repo?: true)

    :ok
  end

  @doc """
  Opens `tenant`'s cell read-only on this node, from the newest snapshot.

  For a node that serves reads of a cell another node writes. Restores the newest
  snapshot over the local file, then opens the cell with a read-only connection: a
  write through a resource raises `AshCell.ReadOnlyCellError`, and a raw write fails
  in SQLite. The cell stays read-only on this node, across closes, until
  `claim/2` takes its lease. Call again to read a newer snapshot.

  Returns `{:ok, %{txid: txid, bytes: bytes}}`, `{:error, :not_found}` for a cell
  that has never shipped, or `{:error, :lease_held}` while this node holds the
  lease, because restoring would replace its unshipped writes.
  """
  @spec open_read_only(term()) :: {:ok, map()} | {:error, term()}
  def open_read_only(tenant) do
    cell_key = AshCell.CellKey.resolve(tenant)
    store = require_store!(cell_key)
    owner = AshCell.Manager.owner()

    with :ok <- refuse_held(store, cell_key, owner),
         {:ok, restored} <- AshCell.Replicator.restore(store, cell_key),
         _was? = AshCell.Manager.set_read_only(cell_key, true),
         {:ok, _cell} <- AshCell.Manager.ensure_started(cell_key) do
      {:ok, restored}
    end
  end

  # The store as well as the manager, because the manager forgets a lease when the
  # cell closes while the store still says this node holds it.
  defp refuse_held(store, cell_key, owner) do
    cond do
      AshCell.Manager.lease(cell_key) -> {:error, :lease_held}
      AshCell.Lease.holder(store, cell_key) == {:ok, owner} -> {:error, :lease_held}
      true -> :ok
    end
  end

  # Two claims on one node race each other's conditional write, and the loser is
  # told the cell is held by its own owner. The retry takes the renewal path.
  defp claim_lease(store, cell_key, owner, opts) do
    case AshCell.Lease.claim(store, cell_key, owner, opts) do
      {:error, {:held_by, ^owner}} -> AshCell.Lease.claim(store, cell_key, owner, opts)
      result -> result
    end
  end

  # Decided from the store's lease rather than the manager's. The manager forgets a
  # lease when the cell closes, while the store still says this node holds it, and
  # restoring then replaced the local writes made since the last shipment. A
  # renewal with no local file -- a node back on an empty disk inside its own lease
  # -- has nothing to keep, and must not ship an empty database as the newest one.
  defp maybe_restore(store, cell_key, %AshCell.Lease{renewed?: true}) do
    if File.exists?(AshCell.path_for(cell_key)), do: :ok, else: restore_newest(store, cell_key)
  end

  defp maybe_restore(store, cell_key, _taken), do: restore_newest(store, cell_key)

  # A cell with no snapshot yet has never shipped, so there is nothing to restore
  # and it starts empty.
  defp restore_newest(store, cell_key) do
    case AshCell.Replicator.restore(store, cell_key) do
      {:ok, _} -> :ok
      {:error, :not_found} -> :ok
      error -> error
    end
  end

  @doc """
  Hands every resident cell over and releases its lease.

  Call before the node goes away. Runs automatically on supervised shutdown; see
  `AshCell.Drain` for why the ordering inside it matters.
  """
  defdelegate drain(opts \\ []), to: AshCell.Drain, as: :run

  @doc """
  The snapshot timeline for a cell, oldest first. See `AshCell.History.list/2`.
  """
  def history(tenant) do
    cell_key = AshCell.CellKey.resolve(tenant)
    AshCell.History.list(require_store!(cell_key), cell_key)
  end

  @doc """
  Branches a cell at a point in its history. See `AshCell.Branch.fork/3`.

      {:ok, record} = AshCell.fork("acme", to: "acme@pr-1234", from: 209)

  Keep the returned record: `merge/1` needs it, and nothing in either cell
  remembers where a branch came from.
  """
  def fork(tenant, opts) do
    opts = Keyword.update!(opts, :to, &AshCell.CellKey.resolve/1)
    origin = AshCell.CellKey.resolve(tenant)

    with {:ok, store} <- same_store(origin, opts[:to]) do
      AshCell.Branch.fork(store, origin, opts)
    end
  end

  @doc """
  Fast-forwards a branch's origin to the branch, or refuses. See
  `AshCell.Branch.merge/2`.
  """
  def merge(%AshCell.Branch{} = record) do
    with {:ok, store} <- same_store(record.origin, record.branch) do
      AshCell.Branch.merge(store, record)
    end
  end

  @doc "Deletes a branch's database, snapshots, and lease. See `AshCell.Branch.drop/2`."
  def drop_branch(%AshCell.Branch{} = record),
    do: AshCell.Branch.drop(require_store!(record.branch), record)

  # A branch is a copy of a snapshot inside one store. Copying between two stores
  # would move a cell's data out of the bucket its key names, so it is refused.
  defp same_store(origin, branch) do
    case {require_store!(origin), require_store!(branch)} do
      {store, store} -> {:ok, store}
      _ -> {:error, :cross_store_branch}
    end
  end

  # Branching reads and writes the snapshot history, so unlike the rest of the
  # runtime it cannot degrade gracefully for a fleet with no object store -- there
  # would be no history to branch from. Say that, rather than failing later on a nil.
  defp require_store!(cell_key) do
    AshCell.Manager.store(cell_key) ||
      raise """
      branching needs an object store, and this fleet has none configured.

      A branch is a copy of a snapshot, and snapshots live in the store. Configure
      one on the AshCell supervisor (`store:`) to use #{inspect(__MODULE__)}.fork/2.
      """
  end

  @doc "Per-cell stats for the resident fleet."
  def fleet do
    for cell_key <- AshCell.Registry.resident_cells(),
        {:ok, pid} <- [AshCell.Registry.lookup(cell_key)] do
      AshCell.Cell.info(pid)
    end
  end

  @doc false
  def repo, do: AshCell.Manager.config().repo
end
