defmodule RelationsMemory.Projection do
  @moduledoc false
  alias Lemieux.Contract

  @max_subjects 64
  @max_links 128
  @max_pins 64
  @digest ~r/\A[a-f0-9]{64}\z/

  @spec build(links :: map(), binding :: String.t()) :: {:ok, map()} | :error
  def build(%{subjects: subjects} = links, binding)
      when is_map(subjects) and map_size(subjects) in 1..@max_subjects do
    renames = Map.get(links, :renames, [])
    dependencies = Map.get(links, :dependencies, [])

    with true <- Map.keys(links) -- [:subjects, :renames, :dependencies] == [],
         true <- bounded?(renames, 0, @max_subjects - map_size(subjects)),
         true <- bounded?(dependencies, 0, @max_links),
         {:ok, nodes} <- nodes(subjects, renames, binding),
         {:ok, edges} <- edges(nodes, dependencies),
         pins = nodes |> Map.values() |> Enum.flat_map(& &1["pins"]) |> Enum.uniq(),
         true <- length(pins) <= @max_pins do
      digest = Contract.digest(%{"nodes" => nodes, "edges" => edges})
      {:ok, %{nodes: nodes, edges: edges, pins: pins, digest: digest}}
    else
      _ -> :error
    end
  end

  def build(_, _), do: :error

  defp bounded?(rows, lo, hi) when length(rows) >= lo and length(rows) <= hi, do: true
  defp bounded?(_, _, _), do: false

  defp nodes(subjects, renames, binding) do
    current =
      for {term, rows} <- subjects, valid?(term), bounded?(rows, 1, 8), do: {id(term), rows, nil}

    prior =
      for {old, new, ref} <- renames, valid?(old) and valid?(new), do: {id(old), [ref], id(new)}

    nodes =
      Map.new(current ++ prior, fn {name, refs, target} ->
        {name, %{"pins" => Enum.map(refs, &pin(&1, binding)), "next" => target}}
      end)

    if map_size(nodes) == map_size(subjects) + length(renames) and
         Enum.all?(nodes, fn {key, node} ->
           pins = node["pins"]
           nil not in pins and Enum.uniq(pins) == pins and terminal?(nodes, key, 3)
         end), do: {:ok, nodes}, else: :error
  end

  defp terminal?(nodes, name, depth) do
    case nodes[name] do
      %{"next" => nil} -> true
      %{"next" => target} when depth > 0 -> terminal?(nodes, target, depth - 1)
      _ -> false
    end
  end

  defp edges(nodes, pairs) do
    edges =
      for {child, parent} <- pairs,
          valid?(child) and valid?(parent),
          a = id(child),
          b = id(parent),
          a != b,
          match?(%{"next" => nil}, nodes[a]) and match?(%{"next" => nil}, nodes[b]),
          uniq: true,
          do: [a, b]

    if length(edges) == length(pairs), do: {:ok, Enum.sort(edges)}, else: :error
  end

  defp pin(%{"key" => key, "revision" => revision} = ref, binding)
       when is_binary(key) and is_binary(revision) do
    if Regex.match?(@digest, key) and Regex.match?(@digest, revision) and
         Map.get(ref, "collection", binding) == binding,
       do: Map.take(ref, ~w(key revision))
  end

  defp pin(_, _), do: nil

  @spec route(query :: map()) :: {:ok, map()} | {:error, :invalid_query}
  def route(%{relation: relation, subject: subject} = query)
      when relation in [:lineage, :current, :dependencies, :impact] do
    hops = Map.get(query, :hops, 3)

    if valid?(subject) and hops in 1..3 and Map.keys(query) -- [:relation, :subject, :hops] == [],
      do: {:ok, %{id: id(subject), relation: relation, hops: hops}},
      else: {:error, :invalid_query}
  end

  def route(_), do: {:error, :invalid_query}

  defp valid?(s),
    do: is_binary(s) and byte_size(s) in 1..256 and String.valid?(s) and String.trim(s) != ""

  defp id(term),
    do: term |> String.normalize(:nfkc) |> String.trim() |> String.downcase() |> Contract.sha256()
end
