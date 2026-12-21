defmodule RelationsMemory do
  @moduledoc """
  Optional storage and relationship lookup for Lemieux hosts.

  Use `RelationsMemory.Backend` for keyed storage. For approved episode
  links, call `project/4` and pass the resulting handle to `candidates/3`.
  The graph stores opaque subject identifiers, edges and revision pins.
  Only Lemieux can resolve those pins into evidence. This module has no
  extension or session hooks and never reads a transcript.

  A handle represents one completely readable partition. Use a dedicated
  `Relations.Stores` manager. Supply a local `:authorize` callback taking
  the operation (`:publish` or `:read`), scope, epoch and positive monotonic
  projection version. Return `:allow` only for a host-approved complete
  generation. Return `:pending` during any catch-up and `:deny` otherwise.
  Change the epoch when access changes. The host is responsible for
  validating the relationships and approving every routing name.
  """
  alias Lemieux.Memory.Episodes
  alias Relations.Stores
  alias RelationsMemory.{Graph, Projection}

  @typedoc "Trusted host handle for one version of an authorized partition."
  @type t :: %__MODULE__{}
  @derive {Inspect, only: [:version]}
  @enforce_keys [:manager, :partition, :binding, :version, :digest, :pins, :authorize]
  defstruct @enforce_keys

  @doc """
  Atomically install the complete link set for this version. Supply a map
  of subjects to current episode references in `:subjects`, plus optional
  `:renames` triples of old name, new name and rename reference, and
  `:dependencies` pairs of consumer and dependency. An identical replay
  is safe. Replacing a projection requires a higher version.
  """
  @spec project(manager :: atom(), grant :: Episodes.t(), links :: map(), options :: keyword()) ::
          {:ok, t()} | {:error, term()}
  def project(manager, %Episodes{} = grant, links, options) when is_atom(manager) do
    with true <- Keyword.keyword?(options),
         {:ok, config} <- Keyword.validate(options, [:authorize, :version]),
         true <-
           is_function(config[:authorize], 4) and config[:version] in 1..9_223_372_036_854_775_807,
         binding = Episodes.binding_digest(grant),
         {:ok, plan} <- Projection.build(links, binding) do
      handle = %__MODULE__{
        manager: manager,
        partition: "links-" <> binding,
        binding: binding,
        version: config[:version],
        digest: plan.digest,
        pins: plan.pins,
        authorize: config[:authorize]
      }

      with :ok <- check(handle, grant, :publish),
           {:ok, graph} <- open(handle),
           :ok <- Graph.publish(graph, handle, plan),
           :ok <- check(handle, grant, :publish),
           do: {:ok, handle}
    else
      _ -> {:error, :invalid_projection}
    end
  end

  def project(_, _, _, _), do: {:error, :invalid_projection}

  @doc """
  Return exact key and revision pairs only. `:current` follows renames to
  current citations. `:lineage` includes each supporting rename in order.
  `:impact` and `:dependencies` follow reverse and forward edges from the
  current name for one to three hops. An unknown name yields no results.
  A partial partition or a batch wider than the grant yields an error.
  """
  @spec candidates(index :: t(), grant :: Episodes.t(), query :: map()) ::
          {:ok, [map()]} | {:error, term()}
  def candidates(%__MODULE__{} = index, %Episodes{} = grant, query) do
    with {:ok, route} <- Projection.route(query),
         :ok <- check(index, grant, :read),
         {:ok, graph} <- open(index),
         {:ok, pins} <- Graph.lookup(graph, index, route),
         true <- length(pins) <= grant.max_results or {:error, :over_budget},
         true <- pins -- index.pins == [] or {:error, :stale},
         :ok <- check(index, grant, :read),
         :ok <- Graph.current(graph, index),
         do: {:ok, pins}
  end

  defp check(index, grant, operation) do
    with true <- index.binding == Episodes.binding_digest(grant),
         :allow <- index.authorize.(operation, grant.scope, grant.epoch, index.version),
         :allow <- grant.authorize.(:search, nil) do
      # Requiring every pin prevents a hidden intermediate node from
      # affecting a visible destination. Do this before opening a store.
      index.pins
      |> Enum.chunk_every(grant.max_results)
      |> Enum.reduce_while(:ok, fn batch, _ ->
        case Episodes.fetch(grant, batch) do
          {:ok, _} -> {:cont, :ok}
          error -> {:halt, error}
        end
      end)
    else
      :pending -> {:error, :capture_pending}
      _ -> {:error, :unauthorized}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  defp open(index) do
    case Stores.open(index.manager, index.partition) do
      {:ok, graph} -> {:ok, graph}
      {:error, :capacity} -> {:error, :busy}
      _ -> {:error, :unavailable}
    end
  rescue
    ArgumentError -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end
end
