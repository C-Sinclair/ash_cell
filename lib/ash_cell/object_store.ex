defmodule AshCell.ObjectStore do
  @moduledoc """
  The bit of S3 this whole design rests on: **conditional writes**.

  `If-None-Match: *` makes a PUT succeed only when the key does not yet exist, and
  `If-Match: <etag>` makes it succeed only when the key still holds the version you
  read. Those two turn an object store into a linearizable compare-and-swap
  register, which is the primitive you would otherwise need Raft, etcd, or
  ZooKeeper to get.

  Works against anything S3-compatible. Tested here against MinIO. `:req_options`
  passes extra options to every `Req` request, such as timeouts or retries.
  """

  defstruct [:endpoint, :bucket, :region, :access_key_id, :secret_access_key, req_options: []]

  @type t :: %__MODULE__{}

  def new(opts) do
    %__MODULE__{
      endpoint: Keyword.fetch!(opts, :endpoint),
      bucket: Keyword.fetch!(opts, :bucket),
      region: Keyword.get(opts, :region, "us-east-1"),
      access_key_id: Keyword.fetch!(opts, :access_key_id),
      secret_access_key: Keyword.fetch!(opts, :secret_access_key),
      req_options: Keyword.get(opts, :req_options, [])
    }
  end

  @doc """
  Writes `body` to `key`.

  Options:

    * `:if_none_match` — when `true`, the write only succeeds if the key does not
      exist. A losing racer gets `{:error, :precondition_failed}`.
    * `:if_match` — an ETag; the write only succeeds if the key still holds it.

  Returns `{:ok, etag}`.
  """
  def put(store, key, body, opts \\ []) do
    headers =
      []
      |> maybe_header("if-none-match", if(opts[:if_none_match], do: "*"))
      |> maybe_header("if-match", opts[:if_match])

    request(store, :put, key, body: body, headers: headers)
    |> case do
      {:ok, %{status: status} = resp} when status in 200..299 ->
        {:ok, etag(resp)}

      # 412 is the conditional write losing. 409 is S3/MinIO reporting a
      # concurrent conditional write to the same key; for our purposes both mean
      # "someone else got there first", and the caller must not assume it won.
      {:ok, %{status: status}} when status in [409, 412] ->
        {:error, :precondition_failed}

      {:ok, %{status: status, body: body}} ->
        {:error, {:unexpected_status, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def get(store, key) do
    with {:ok, object} <- get_object(store, key) do
      {:ok, object.body, object.etag}
    end
  end

  @doc """
  Reads `key` with the store's timestamps, from the same GET as `get/2`.

  Returns `{:ok, %{body:, etag:, last_modified:, date:}}`. `last_modified` is when
  the store accepted the object's current version and `date` is when it answered,
  both on the store's clock in Unix milliseconds, to the second, or `nil` when the
  store sent no such header.
  """
  def get_object(store, key) do
    case request(store, :get, key) do
      {:ok, %{status: 200} = resp} ->
        {:ok,
         %{
           body: resp.body,
           etag: etag(resp),
           last_modified: http_date(resp, "last-modified"),
           date: http_date(resp, "date")
         }}

      {:ok, %{status: 404}} ->
        {:error, :not_found}

      {:ok, %{status: status}} ->
        {:error, {:unexpected_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def delete(store, key) do
    case request(store, :delete, key) do
      {:ok, %{status: status}} when status in 200..299 or status == 404 -> :ok
      {:ok, %{status: status}} -> {:error, {:unexpected_status, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Keys under `prefix`. Used to find a tenant's newest snapshot.

  Follows ListObjectsV2 pagination, so every key is returned or the call fails.
  `:max_keys` sets the page size and exists for tests.
  """
  def list(store, prefix, opts \\ []) do
    with {:ok, entries} <- list_details(store, prefix, opts) do
      {:ok, Enum.map(entries, & &1.key)}
    end
  end

  @doc """
  Entries under `prefix` as `%{key:, bytes:, modified_at:}`.

  The same request `list/2` makes, reading the rest of the response. A caller that
  wants sizes would otherwise issue a HEAD per key, which for a cell's snapshot
  history is one round trip per point in its history.

  `modified_at` is the object store's clock, not this node's, and it is the time the
  snapshot was *received* rather than the time the transaction committed. Close
  enough to label a point in history for an operator; not a timestamp to order
  anything by. The txid is what orders snapshots.
  """
  def list_details(store, prefix, opts \\ []) do
    list_pages(store, prefix, opts, nil, [])
  end

  # A failed page fails the whole listing: a partial list would let
  # `AshCell.Replicator.latest_txid/2` adopt a low high-water mark (ADR-08).
  defp list_pages(store, prefix, opts, token, pages) do
    with {:ok, body} <- list_body(store, prefix, opts, token) do
      pages = [parse_entries(body) | pages]

      case {tag(body, "IsTruncated"), tag(body, "NextContinuationToken")} do
        {"true", next} when is_binary(next) and next != "" ->
          list_pages(store, prefix, opts, next, pages)

        {"true", _} ->
          {:error, :truncated_without_continuation_token}

        _ ->
          {:ok, pages |> Enum.reverse() |> Enum.concat()}
      end
    end
  end

  defp parse_entries(body) do
    ~r|<Contents>(.*?)</Contents>|s
    |> Regex.scan(body)
    |> Enum.map(fn [_, entry] -> parse_entry(entry) end)
    |> Enum.reject(&is_nil(&1.key))
  end

  defp parse_entry(entry) do
    %{
      key: tag(entry, "Key"),
      bytes: entry |> tag("Size") |> to_integer(),
      modified_at: entry |> tag("LastModified") |> to_datetime()
    }
  end

  defp tag(entry, name) do
    case Regex.run(~r|<#{name}>([^<]*)</#{name}>|, entry) do
      [_, value] -> value
      nil -> nil
    end
  end

  defp to_integer(nil), do: nil

  defp to_integer(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> nil
    end
  end

  defp to_datetime(nil), do: nil

  defp to_datetime(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end

  defp list_body(store, prefix, opts, token) do
    params =
      [{"list-type", "2"}, {"prefix", prefix}]
      |> maybe_param("max-keys", opts[:max_keys])
      |> maybe_param("continuation-token", token)

    # Query parameters must go through Req's `:params` so they are part of the
    # canonical request SigV4 signs. Interpolating them into the URL string
    # produces a valid-looking request that the server rejects with 403.
    Req.new(
      [
        method: :get,
        url: "#{store.endpoint}/#{store.bucket}",
        params: params,
        decode_body: false
      ] ++ store.req_options
    )
    |> sign(store)
    |> Req.request()
    |> case do
      {:ok, %{status: 200, body: body}} ->
        {:ok, to_string(body)}

      {:ok, %{status: status}} ->
        {:error, {:unexpected_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp request(store, method, key, opts \\ []) do
    # Objects are opaque bytes. A store may label a lease JSON, and Req would decode it.
    Req.new(
      [method: method, url: "#{store.endpoint}/#{store.bucket}/#{key}", decode_body: false] ++
        Keyword.take(opts, [:body, :headers]) ++ store.req_options
    )
    |> sign(store)
    |> Req.request()
  end

  defp sign(req, store) do
    Req.Request.put_new_option(req, :aws_sigv4,
      access_key_id: store.access_key_id,
      secret_access_key: store.secret_access_key,
      region: store.region,
      service: :s3
    )
  end

  defp maybe_param(params, _name, nil), do: params
  defp maybe_param(params, name, value), do: params ++ [{name, to_string(value)}]

  defp maybe_header(headers, _name, nil), do: headers
  defp maybe_header(headers, name, value), do: [{name, value} | headers]

  @months ~w(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec)

  # RFC 9110's IMF-fixdate, which is the form S3 and MinIO send:
  # "Sun, 01 Nov 2026 22:02:43 GMT".
  defp http_date(resp, header) do
    with [value | _] <- Req.Response.get_header(resp, header),
         [_, day, month, year, time] <-
           Regex.run(~r/^\w{3}, (\d{2}) (\w{3}) (\d{4}) (\d{2}:\d{2}:\d{2}) GMT$/, value),
         month when is_integer(month) <- Enum.find_index(@months, &(&1 == month)),
         {:ok, datetime, 0} <-
           DateTime.from_iso8601(
             "#{year}-#{String.pad_leading(Integer.to_string(month + 1), 2, "0")}-#{day}T#{time}Z"
           ) do
      DateTime.to_unix(datetime, :millisecond)
    else
      _ -> nil
    end
  end

  defp etag(resp) do
    resp
    |> Req.Response.get_header("etag")
    |> List.first()
    |> case do
      nil -> nil
      tag -> String.trim(tag, "\"")
    end
  end
end
