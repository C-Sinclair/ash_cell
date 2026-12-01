# Check: does this object store honour the conditional writes AshCell's leases rest on?
#
# AshCell.Lease reserves each generation with `If-None-Match: *`, and renews and
# releases a lease with `If-Match`. A store that accepts a create it should refuse lets
# two nodes both believe they own a cell. Some stores document the headers and ignore
# them, or honour them only on some buckets, so this asks the store itself rather than
# its docs.
#
# The last check, concurrent If-Match swaps, is reported as a note. AshCell does not
# rely on If-Match being atomic: a takeover is decided by the generation marker, and a
# renewal checks for a later generation afterwards. Neon Object Storage fails it.
#
#     ASHCELL_S3_ENDPOINT=https://fsn1.your-objectstorage.com \
#     ASHCELL_S3_REGION=fsn1 \
#     ASHCELL_S3_BUCKET=ompli-check \
#     ASHCELL_S3_ACCESS_KEY_ID=... \
#     ASHCELL_S3_SECRET_ACCESS_KEY=... \
#     mix run scripts/conditional_writes_check.exs
#
# Every key it writes is under `conditional-check/<run>/` and is deleted at the end.
# Exits 1 if any check other than the note fails.

alias AshCell.ObjectStore

env = fn name ->
  System.get_env(name) || raise "set #{name}"
end

store =
  ObjectStore.new(
    endpoint: env.("ASHCELL_S3_ENDPOINT"),
    bucket: env.("ASHCELL_S3_BUCKET"),
    region: System.get_env("ASHCELL_S3_REGION", "us-east-1"),
    access_key_id: env.("ASHCELL_S3_ACCESS_KEY_ID"),
    secret_access_key: env.("ASHCELL_S3_SECRET_ACCESS_KEY")
  )

racers = String.to_integer(System.get_env("RACERS", "20"))
prefix = "conditional-check/#{System.system_time(:millisecond)}/"
key = fn name -> prefix <> name end

defmodule Check do
  def run(name, fun) do
    case fun.() do
      :ok ->
        IO.puts("pass  #{name}")
        true

      {:fail, detail} ->
        IO.puts("FAIL  #{name}\n      #{detail}")
        false
    end
  end

  def note(name, fun) do
    case fun.() do
      :ok -> IO.puts("pass  #{name}")
      {:fail, detail} -> IO.puts("note  #{name}\n      #{detail}")
    end
  end

  def refused?({:error, :precondition_failed}), do: true
  # AWS answers 404 for If-Match on a missing key, which also refuses the write.
  def refused?({:error, {:unexpected_status, 404, _}}), do: true
  def refused?(_), do: false

  def race(n, fun) do
    1..n
    |> Task.async_stream(fun, max_concurrency: n, timeout: 30_000, ordered: false)
    |> Enum.map(fn {:ok, result} -> result end)
  end

  # One winner, every loser refused, and the stored body is the winner's.
  def check_race(store, key, results) do
    winners = for {{:ok, _}, n} <- results, do: n

    others =
      for {result, _} <- results, not match?({:ok, _}, result), not refused?(result), do: result

    case {winners, others, AshCell.ObjectStore.get(store, key)} do
      {[n], [], {:ok, body, _}} ->
        if body == "racer #{n}",
          do: :ok,
          else: {:fail, "racer #{n} won but the key holds #{inspect(body)}"}

      {winners, [], _} ->
        {:fail, "#{length(winners)} racers succeeded: #{inspect(Enum.sort(winners))}"}

      {_, others, _} ->
        {:fail, "unexpected answers: #{inspect(Enum.uniq(others))}"}
    end
  end
end

IO.puts("store #{store.endpoint}/#{store.bucket}, prefix #{prefix}\n")

case ObjectStore.list(store, prefix) do
  {:ok, _} -> :ok
  {:error, reason} -> raise "cannot reach the bucket: #{inspect(reason)}"
end

created = ObjectStore.put(store, key.("create"), "first", if_none_match: true)

results = [
  Check.run("If-None-Match: * creates a key that does not exist", fn ->
    if match?({:ok, _}, created), do: :ok, else: {:fail, inspect(created)}
  end),
  Check.run("If-None-Match: * is refused when the key exists", fn ->
    result = ObjectStore.put(store, key.("create"), "second", if_none_match: true)

    cond do
      Check.refused?(result) -> :ok
      match?({:ok, _}, result) -> {:fail, "the second create succeeded and overwrote the key"}
      true -> {:fail, inspect(result)}
    end
  end),
  Check.run("If-Match with the current ETag replaces the object", fn ->
    {:ok, etag} = ObjectStore.put(store, key.("swap"), "v1", if_none_match: true)

    case ObjectStore.put(store, key.("swap"), "v2", if_match: etag) do
      {:ok, _} -> :ok
      other -> {:fail, inspect(other)}
    end
  end),
  Check.run("If-Match with a stale ETag is refused", fn ->
    {:ok, stale} = ObjectStore.put(store, key.("stale"), "v1", if_none_match: true)
    {:ok, _} = ObjectStore.put(store, key.("stale"), "v2", if_match: stale)
    result = ObjectStore.put(store, key.("stale"), "v3", if_match: stale)

    cond do
      Check.refused?(result) -> :ok
      match?({:ok, _}, result) -> {:fail, "a write with a stale ETag succeeded"}
      true -> {:fail, inspect(result)}
    end
  end),
  Check.run("If-Match on a missing key is refused", fn ->
    result = ObjectStore.put(store, key.("missing"), "v1", if_match: ~s("0123456789abcdef"))

    cond do
      Check.refused?(result) -> :ok
      match?({:ok, _}, result) -> {:fail, "a write to a missing key with If-Match succeeded"}
      true -> {:fail, inspect(result)}
    end
  end),
  Check.run("#{racers} concurrent If-None-Match: * creates: exactly one wins", fn ->
    results =
      Check.race(racers, fn n ->
        {ObjectStore.put(store, key.("race-create"), "racer #{n}", if_none_match: true), n}
      end)

    Check.check_race(store, key.("race-create"), results)
  end)
]

Check.note(
  "#{racers} concurrent If-Match swaps from one ETag: exactly one wins (not relied on)",
  fn ->
    {:ok, etag} = ObjectStore.put(store, key.("race-swap"), "start", if_none_match: true)

    results =
      Check.race(racers, fn n ->
        {ObjectStore.put(store, key.("race-swap"), "racer #{n}", if_match: etag), n}
      end)

    Check.check_race(store, key.("race-swap"), results)
  end
)

{:ok, keys} = ObjectStore.list(store, prefix)
Enum.each(keys, &ObjectStore.delete(store, &1))

if Enum.all?(results) do
  IO.puts("\nall checks passed")
else
  IO.puts(
    "\n#{Enum.count(results, &(!&1))} check(s) failed: do not use this store for AshCell leases"
  )

  System.halt(1)
end
