if Code.ensure_loaded?(Plug) do
  defmodule AshCell.Plug.OwnerRouting do
    @moduledoc """
    Sends a request to the node that owns the tenant's cell.

    ## Why this is the right place

    A cell can only be open on one node. A request that lands anywhere else has
    three options: proxy every query across the network (throwing away the
    colocation that makes this architecture worth having), steal the lease (a
    handover per request, thrashing between nodes), or send the *request* to the
    data. The third is the only one that keeps the property the design is built on.

    The websocket upgrade is an ordinary HTTP request, so it can be routed the same
    way as any other. That matters for reconnects: it is the difference between a
    client landing on the owner first time, and bouncing between nodes discovering
    ownership by trial and error while a user watches a spinner.

    ## Two transports

      * **Fly.io** — respond with `fly-replay`, and the platform re-issues the
        request against the named instance. No proxying, no extra hop.
      * **A redirect** — a `{:redirect, fun}` callback builds the `location` for a 307.
      * **None** — `transport: :none`, for single-node deployments and development.
        There is no other node to send a request to, so a cell another node holds is
        answered with 503 and `retry-after` until that node releases it, which on a
        rolling deploy is the old container draining.

    ## Usage

        plug AshCell.Plug.OwnerRouting,
          tenant: &MyAppWeb.Tenancy.from_conn/1,
          store: {MyApp.ObjectStore, :config, []}

    ## What it does with each lease

      * **Held by this node, as the manager records it** — served, without asking the
        store. `AshCell.LeaseRenewer` keeps that lease current and fences the cell if
        it is lost.
      * **Unclaimed or expired, or naming this node after a restart or a close** —
        `AshCell.claim/2` takes or renews it here, then the request is served. A
        claim that loses a race to another node routes to the winner.
      * **Held by another node** — routed there by the transport.
      * **The store cannot be read, or the claim fails** — 503. Serving without a
        lease would write into a local file that never ships and that the next claim
        restores over.

    ## What it deliberately does not do

    It does not *wait* for ownership to settle. If the lease is unclaimed, this node
    takes it and serves. Blocking a user's request on a distributed handover is
    slower than the handover is worth.
    """
    @behaviour Plug

    require Logger

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(conn, opts) do
      with {:ok, tenant} <- fetch_tenant(conn, opts),
           cell_key = AshCell.CellKey.resolve(tenant),
           store when not is_nil(store) <- resolve_store(opts, cell_key) do
        if held_here?(cell_key),
          do: conn,
          else: settle(conn, tenant, store, cell_key, opts)
      else
        _ -> conn
      end
    end

    defp settle(conn, tenant, store, cell_key, opts) do
      local = local_owner(opts)

      case AshCell.Lease.holder(store, cell_key) do
        {:ok, owner} when owner in [nil, :expired, local] -> claim(conn, tenant, local, opts)
        {:ok, owner} -> route_elsewhere(conn, owner, opts)
        {:error, reason} -> unavailable(conn, cell_key, {:store, reason})
      end
    end

    defp claim(conn, tenant, local, opts) do
      case AshCell.claim_unless_held(tenant) do
        {:ok, _lease} ->
          conn

        {:error, {:held_by, owner}} when owner != local ->
          route_elsewhere(conn, owner, opts)

        {:error, reason} ->
          unavailable(conn, AshCell.CellKey.resolve(tenant), {:claim, reason})
      end
    end

    defp route_elsewhere(conn, owner, opts) do
      case Keyword.get(opts, :transport, :fly) do
        :fly ->
          conn
          |> Plug.Conn.put_resp_header("fly-replay", "instance=#{owner}")
          |> Plug.Conn.send_resp(307, "")
          |> Plug.Conn.halt()

        {:redirect, fun} when is_function(fun, 2) ->
          conn
          |> Plug.Conn.put_resp_header("location", fun.(conn, owner))
          |> Plug.Conn.send_resp(307, "")
          |> Plug.Conn.halt()

        :none ->
          conn
          |> Plug.Conn.put_resp_header("retry-after", "1")
          |> Plug.Conn.send_resp(503, "")
          |> Plug.Conn.halt()
      end
    end

    defp unavailable(conn, cell_key, reason) do
      Logger.warning("cell #{inspect(cell_key)} not served: #{inspect(reason)}")

      conn
      |> Plug.Conn.put_resp_header("retry-after", "1")
      |> Plug.Conn.send_resp(503, "")
      |> Plug.Conn.halt()
    end

    defp held_here?(cell_key) do
      AshCell.Manager.lease(cell_key) != nil
    catch
      :exit, _ -> false
    end

    defp fetch_tenant(conn, opts) do
      case Keyword.get(opts, :tenant) do
        fun when is_function(fun, 1) ->
          case fun.(conn) do
            nil -> :error
            tenant -> {:ok, tenant}
          end

        nil ->
          :error
      end
    end

    defp resolve_store(opts, cell_key) do
      case Keyword.get(opts, :store) do
        {mod, fun, args} -> apply(mod, fun, args)
        nil -> safe_manager_store(cell_key)
        store -> AshCell.ObjectStore.Router.resolve(store, cell_key)
      end
    end

    # The manager may not be running yet during boot, and a request arriving then
    # should be served rather than 500.
    defp safe_manager_store(cell_key) do
      AshCell.Manager.store(cell_key)
    catch
      :exit, _ -> nil
    end

    # The claim writes the manager's owner into the lease, so that is the default.
    defp local_owner(opts) do
      Keyword.get_lazy(opts, :owner, fn ->
        try do
          AshCell.Manager.owner()
        catch
          :exit, _ -> to_string(node())
        end
      end)
    end
  end
end
