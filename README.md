# Relations storage and relationship lookup for Lemieux

An embedding application can keep keyed decisions in Relations and use
graph traversal to find approved episode references. Lemieux owns the
history, authorization, selection, quote budget, delivery and receipts.
The adapter has no extension mount, transcript reader, model calls,
automatic capture, vector index or prompt hook.

## Migrating from the passive extension

Version 0.2 removes `{RelationsMemory, ...}` from the extension API.
A stale mount fails assembly with `:not_an_extension`. Remove that mount
and its separate capture and receipt callbacks from every reader and
writer, including background workers. Drain in-flight work. Rebuild host
configuration and restart before allowing new sessions. Existing
`RelationsMemory.Backend` grants and `Migration.copy/3` remain supported.

1. Disable reads of the former passage store. Rotate the host grant epoch.
   Retain or destroy old passages, vectors, receipts, transcripts and
   backups under your own policy. An upgrade leaves these files in place.
2. Verify source identity, current consent, corrections, expiry and
   withdrawal against the authoritative history. Admit only approved
   source spans to `Lemieux.Memory.Episodes`. Never promote a historical
   graph hit directly into a new grant.
3. For linked records, provision a **separate private root** and publish
   a fresh projection. Verify selection, withdrawal and retry before
   switching readers. If lookup fails, disable it while repairing the
   projection. Re-enabling the legacy injector can disclose stale text.

## Resolve a relationship

Pin the revisions in [mix.exs](mix.exs) and commit the host lockfile.
Supervise `{Relations.Stores, name: MyApp.Links, root: private_root,
max_open: 4}` in your application. Give each manager a unique name and
root. The host supplies a current `history` grant with a readiness check
against committed writer positions. Use independently approved references
returned by `Lemieux.Memory.Episodes.search/3` for each source.

```elixir
links = %{
  subjects: %{"Swift" => [profile, snapshots], "Billing" => [billing]},
  renames: [{"Lark", "Swift", rename}],
  dependencies: [{"Billing", "Swift"}]
}

{:ok, index} = RelationsMemory.project(MyApp.Links, history, links,
  version: generation, authorize: &MyApp.Links.authorize/4)

{:ok, pairs} = RelationsMemory.candidates(index, history,
  %{relation: :lineage, subject: "Lark"})
{:ok, rows} = Lemieux.Memory.Episodes.fetch(history, pairs)
```

`:current` resolves the current name. `:lineage` also includes each rename
citation, oldest first. `:dependencies` follows consumer to dependency.
`:impact` goes the other way. These traversals resolve the starting name
first, then follow one to three dependency hops (`hops: 3` by default).
Unknown names yield an empty list. An entire route must fit the grant.
A name match supplies no authority.

On Lemieux hosts supporting `episodes: [relationships: ...]`, pass
`fn grant, query -> RelationsMemory.candidates(index, grant, query) end`
to `Lemieux.Extensions.Continuity` alongside the host's `:reader`.
Use `mode: :tool` for explicit search or `:both` with a trusted task
selector returning `{:episodes, %{subject: name, relation: :lineage}}`.
The pinned base also supports direct lookup and fetch as shown above.
A reader must reacquire the current index after a new generation.

### Authorize the full partition

The host authenticates the caller, approves every name and edge, and
binds one wholly searchable partition to a scope and epoch. Split
different permissions into separate partitions. `authorize/4` receives
`:publish` or `:read`, the scope, epoch and positive projection version.
Return `:allow` only for the authorized version and operation, `:pending`
during catch-up, and `:deny` for everything else. Stop reads **before**
changing the authority or a relationship. Commit the source change,
publish the full replacement at a higher version and enable reads of that
version only. Rotate the epoch when access changes.

Each operation checks all source pins before opening a graph and again
after the transaction. A hidden intermediate, withdrawal or superseded
source invalidates the entire projection. Same-version replay requires
identical contents. A changed version makes old handles unusable. After
restart, reconstruct the handle from the approved snapshot by replaying
`project/4`. Keep the authoritative version in the host so restoring a
stale backup cannot restore a grant.

The graph stores normalized name digests, links and key/revision pairs.
Treat the files as sensitive metadata. Names can be guessed. Queries
accept no free-form graph language. Bounds are 64 subjects including old
names, three renames per path, 128 dependency edges, 64 distinct pins,
128 traversal results before deduplication and eight returned pins at most.
Use a small partition and measure reads under the host's deadline.

`RelationsMemory.Route.open/4` remains a utility for a preauthorized
directory of public `{project, store_id, required_terms}` tuples. The host
supplies the verified project and epoch. It opens one unambiguous match
and performs no discovery, receipt, capture or delivery. Keep its manager
separate from the private projections.

## Offline checks

Use the pinned toolchain, `MIX_ENV=test mix deps.get --check-locked`
and `mix test --warnings-as-errors`. Initial setup downloads dependencies
and the pinned native library. Tests use temporary directories on macOS
or glibc Linux (arm64 or x86-64), the embedded graph and a scripted
provider. `RELATIONS_MEMORY_REPORT=1 mix test --seed 101` prints cold
and warm timings for the keyed backend comparison.

## Keyed memory for an embedding application

This separate Mix project supports the pinned Relations commit
`2a54f6518c8512ed82484d557ebd806abca99358` and Relatex 0.3.0 with this
pinned Lemieux checkout on the platforms above. Other combinations are untested.
Use a dedicated `Relations.Stores` manager in your host supervision tree.

```elixir
{:ok, owner} = Relations.Stores.start_link(
  name: MyApp.MemoryGraphs, root: private_graph_root, max_open: 4,
  relatex_options: [statement_timeout: 500, max_in_flight: 8]
)

{:ok, target} = Lemieux.Memory.new(
  scope: {:agent, verified_identity},
  backend: {RelationsMemory.Backend, MyApp.MemoryGraphs},
  authorize: policy
)
```

Use the grant with `Lemieux.Memory` or pass it as `:memory` to
`Lemieux.Extensions.Continuity` under `:agent_memory`. The scope hash selects one graph.
A private `LemieuxMemory` node holds a versioned, checksummed document
with the same key, revision and cleanup limits as the local project
backend. One owner serializes reads and edits through Relatex transactions.
This design rewrites the bounded document on change. It keeps withdrawable
text out of immutable Relations passages and their search index. The host
owns protection, backups, physical data retention and availability.
Capacity returns `{:error, :busy}`, connection failure returns
`{:error, :unavailable}` and an absent key returns `{:error, :not_found}`.
Required recall blocks dispatch on any of these outcomes. There is no
automatic fallback to another graph or directory.

### Migrate a transcript-backed decision

Pause writers, drain delayed deliveries and start with an empty graph.
Select the same scope and TTL policy on both grants. The host verifies
the original session identity, consent and the exact allowed redacted span.

```elixir
{:ok, [row]} = Lemieux.Memory.recall(local_grant, ["press"])
{:ok, ^row} = RelationsMemory.Migration.copy(transcript_store, target, row)
{:ok, [^row]} = Lemieux.Memory.recall(target, ["press"])
```

The copy rereads the source and checks the revision and expiry. Advance
a durable host cursor only after the graph commits. The test kills a
worker before acknowledgement, reopens the graph and retries the same
row. A withdrawn source cannot be redelivered to restore the decision.
The active-row migration omits historical tombstones and the local prune
cutoff. Retire the old queue at cutover. To preserve that history or
operator-only records, replay the host's original ordered write and
withdrawal log instead. Verify every required batch before switching readers.
Stop the example manager with `Supervisor.stop(owner)`.

### Comparison

The report command above also runs the same contract on both grants.
In one macOS arm64 run, both returned quartz, withheld it after revocation
on retry and completed all 20 warm reads. The local record occupied 462
bytes and the closed graph files occupied 2,872 bytes. First reads took
870 µs locally and 8,694 µs reopening the graph. Warm means were 608 µs
and 191 µs respectively. These are single-record observations under test
load, with logical file sizes and no throughput or uptime claim. Prefer the
local backend for a standalone CLI. The graph adapter is useful when the
host already operates a Relations store manager.
