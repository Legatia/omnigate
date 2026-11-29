defmodule OmnigateControl.KeyPresence do
  @moduledoc """
  Which provider keys the data planes lack.

  A text upstream's key lives in the data plane's environment, under the
  name its `api_key_env` gives. A data plane where that variable is not set
  sends requests without a key, and the provider refuses them. Each data
  plane says which of the names its config gives it lacks, with every config
  poll (`dataplane/src/keycheck.zig`): the headers `x-omnigate-instance` and
  `x-omnigate-keys-missing` (names, comma-separated; empty when none). Only
  names, never a value.

  This process keeps the last report of each data plane, and `summary/1`
  says, per variable name, how many of the data planes heard from lately
  lack it. In memory only: after a restart it knows nothing until the next
  polls, a few seconds later.

  Bounds, since a report is input from the network (even if only holders of
  the internal token can send one): at most `@max_instances` data planes, a
  data plane not heard from for `@forget_after_ms` is forgotten, at most
  `@max_names` names of a report are read, each at most `@max_name` bytes of
  letters, digits, `_`, `.` and `-`.
  """

  use GenServer

  @forget_after_ms 60_000
  @max_instances 64
  @max_names 256
  @max_name 128

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc """
  The report of data plane `instance`: `missing` is the header's value.
  Returns `:ok`, or `{:error, reason}` for a report that makes no sense
  (which is then ignored).
  """
  def report(instance, missing, now_ms \\ System.monotonic_time(:millisecond), server \\ __MODULE__) do
    cond do
      not (is_binary(instance) and instance =~ ~r/\A[A-Za-z0-9_-]{1,64}\z/) -> {:error, "bad instance"}
      not is_binary(missing) or byte_size(missing) > @max_names * (@max_name + 1) -> {:error, "bad report"}
      true -> GenServer.call(server, {:report, instance, names(missing), now_ms})
    end
  end

  @doc """
  `%{reporting: n, missing: %{"NAME" => count}}`: how many data planes were
  heard from within the last minute, and for each name at least one of them
  lacks, how many.
  """
  def summary(now_ms \\ System.monotonic_time(:millisecond), server \\ __MODULE__) do
    GenServer.call(server, {:summary, now_ms})
  catch
    # (no process, as in a test without the supervision tree: no reports)
    :exit, _ -> %{reporting: 0, missing: %{}}
  end

  @doc """
  What the dashboard and the admin API say of one key variable: `"set"`
  (every data plane heard from has it), `"missing"` (with how many of how
  many lack it), or `"not reported"` (no data plane has said, as one that
  predates this report, or none running).
  """
  def state(name, summary) do
    case summary do
      %{reporting: 0} -> %{state: "not reported"}
      %{reporting: n, missing: %{^name => m}} -> %{state: "missing", missing_on: m, data_planes: n}
      %{reporting: n} -> %{state: "set", data_planes: n}
    end
  end

  defp names(missing) do
    missing
    |> String.split(",", trim: true)
    |> Enum.take(@max_names)
    |> Enum.filter(&(&1 =~ ~r/\A[A-Za-z0-9_.-]{1,#{@max_name}}\z/))
    |> MapSet.new()
  end

  @impl true
  def init(_opts), do: {:ok, %{}}

  @impl true
  def handle_call({:report, instance, names, now}, _from, state) do
    state = forget_old(state, now)

    if map_size(state) >= @max_instances and not Map.has_key?(state, instance) do
      {:reply, {:error, "too many data planes"}, state}
    else
      {:reply, :ok, Map.put(state, instance, {names, now})}
    end
  end

  def handle_call({:summary, now}, _from, state) do
    state = forget_old(state, now)

    missing =
      Enum.reduce(state, %{}, fn {_instance, {names, _at}}, acc ->
        Enum.reduce(names, acc, &Map.update(&2, &1, 1, fn n -> n + 1 end))
      end)

    {:reply, %{reporting: map_size(state), missing: missing}, state}
  end

  defp forget_old(state, now), do: Map.reject(state, fn {_instance, {_names, at}} -> now - at > @forget_after_ms end)
end
