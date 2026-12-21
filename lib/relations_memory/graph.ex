defmodule RelationsMemory.Graph do
  @moduledoc false
  alias Relations.Graph

  @header "MATCH (m:LmxPartition {binding: $binding}) RETURN m.generation, m.digest"
  @publish """
  MERGE (m:LmxPartition {binding: $binding})
  SET m.generation = $generation, m.digest = $digest
  RETURN m.digest
  """
  @node """
  CREATE (s:LmxSubject {id: $id, pins: $pins, terminal: $terminal})
  RETURN s.id
  """
  @resolve """
  MATCH path=(start:LmxSubject {id: $id})-[:LMX_RENAMED*0..3]->(current:LmxSubject)
  WHERE current.terminal = true
  RETURN current.id, [n IN nodes(path) | n.pins]
  """

  @spec publish(Relations.db(), map(), map()) :: :ok | {:error, term()}
  def publish(graph, index, plan) do
    transaction(graph, fn tx ->
      case header(tx, index) do
        :not_found -> replace(tx, index, plan)
        {:ok, [version, _]} when version < index.version -> replace(tx, index, plan)
        {:ok, [version, digest]} when version == index.version and digest == index.digest -> :ok
        {:ok, [version, _]} when version == index.version -> {:error, :conflict}
        _ -> {:error, :stale}
      end
    end)
  end

  defp header(db, index), do: Graph.one(db, @header, %{"binding" => index.binding})

  # Each authorization boundary has its own dedicated partition. Only the
  # adapter's projection nodes are replaced. Publish the version in the same
  # transaction so no reader can see a partial graph after interruption.
  defp replace(tx, index, plan) do
    params = %{
      "binding" => index.binding,
      "generation" => index.version,
      "digest" => index.digest
    }

    with {:ok, _} <- Graph.rows(tx, "MATCH (n:LmxSubject) DETACH DELETE n"),
         :ok <- write(plan.nodes, &subject(tx, &1)),
         :ok <- write(plan.nodes, &rename(tx, &1)),
         :ok <- write(plan.edges, &link(tx, &1, "LMX_USES")),
         {:ok, [digest]} when digest == index.digest <- Graph.one(tx, @publish, params) do
      :ok
    else
      _ -> {:error, :unavailable}
    end
  end

  defp write(items, apply_one) do
    Enum.reduce_while(items, :ok, fn item, _ ->
      case apply_one.(item) do
        {:ok, [_]} -> {:cont, :ok}
        _ -> {:halt, {:error, :unavailable}}
      end
    end)
  end

  defp subject(tx, {id, attrs}) do
    Graph.one(tx, @node, %{
      "id" => id,
      "pins" => JSON.encode!(attrs["pins"]),
      "terminal" => is_nil(attrs["next"])
    })
  end

  defp rename(_, {id, %{"next" => nil}}), do: {:ok, [id]}
  defp rename(tx, {id, %{"next" => to}}), do: link(tx, [id, to], "LMX_RENAMED")

  defp link(tx, [from, to], kind) do
    query = """
    MATCH (a:LmxSubject {id: $from}), (b:LmxSubject {id: $to})
    CREATE (a)-[:#{kind}]->(b)
    RETURN a.id
    """

    Graph.one(tx, query, %{"from" => from, "to" => to})
  end

  @spec current(Relations.db(), map()) :: :ok | {:error, term()}
  def current(db, index) do
    case header(db, index) do
      {:ok, [version, digest]} when version == index.version and digest == index.digest -> :ok
      _ -> {:error, :stale}
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @spec lookup(Relations.db(), map(), map()) :: {:ok, [map()]} | {:error, term()}
  def lookup(graph, index, route) do
    transaction(graph, fn tx ->
      with :ok <- current(tx, index) do
        case Graph.one(tx, @resolve, %{"id" => route.id}) do
          {:ok, [id, path]} -> candidates(tx, id, path, route)
          :not_found -> {:ok, []}
          _ -> {:error, :stale}
        end
      end
    end)
  end

  defp candidates(_, _, path, %{relation: :lineage}), do: decode(path)
  defp candidates(_, _, path, %{relation: :current}), do: decode([List.last(path)])

  # Only a validated integer literal and a fixed relationship direction
  # enter the traversal. Bound branching and reject a truncated response.
  defp candidates(tx, id, _, %{relation: relation, hops: hops}) when hops in 1..3 do
    edge =
      if relation == :impact, do: "<-[:LMX_USES*1..#{hops}]-", else: "-[:LMX_USES*1..#{hops}]->"

    query = """
    MATCH p=(s:LmxSubject {id: $id})#{edge}(d:LmxSubject)
    WHERE d.id <> s.id
    RETURN length(p), d.id, d.pins LIMIT 129
    """

    case Graph.rows(tx, query, %{"id" => id}) do
      {:ok, rows} when length(rows) <= 128 ->
        rows |> Enum.sort() |> Enum.map(&List.last/1) |> decode()

      {:ok, _} ->
        {:error, :over_budget}

      _ ->
        {:error, :unavailable}
    end
  end

  defp decode(encoded), do: {:ok, encoded |> Enum.flat_map(&JSON.decode!/1) |> Enum.uniq()}

  defp transaction(graph, fun) do
    Graph.run(graph, fun)
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end
end
