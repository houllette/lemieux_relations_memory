defmodule RelationsMemory.CandidatesTest do
  use ExUnit.Case, async: true

  alias Lemieux.{Entry, Harness}
  alias Lemieux.Memory.Episodes
  alias Lemieux.Memory.Episodes.Local
  alias Relations.Stores

  @moduletag :tmp_dir
  setup %{tmp_dir: dir} do
    name = :"candidates_#{System.unique_integer([:positive])}"
    root = Path.join(dir, "graphs")
    start_supervised!({Stores, name: name, root: root, max_open: 1})
    server = start_supervised!({Local, scope: "workspace"})

    control =
      start_supervised!({Agent, fn -> %{permission: :allow, ready: true, hidden: nil} end})

    {:ok, grant} =
      Episodes.new(
        scope: "workspace",
        epoch: "one",
        backend: {Local, server},
        ready: fn -> Agent.get(control, & &1.ready) end,
        authorize: fn
          :read, pin -> if Agent.get(control, & &1.hidden) == pin["key"], do: :deny, else: :allow
          _, nil -> :allow
        end
      )

    authorize = fn _operation, "workspace", "one", _version ->
      Agent.get(control, & &1.permission)
    end

    pins =
      Map.new(
        [
          {:rename, "Lark is now called Tern."},
          {:rename2, "Tern is now called Swift."},
          {:limit, "For Swift use the quartz profile."},
          {:backup, "For Swift also enable snapshots."},
          {:interface, "The billing module uses the Swift interface."},
          {:worker, "The retry worker uses the billing module."}
        ],
        fn {key, text} -> {key, remember(grant, Atom.to_string(key), text)} end
      )

    links = %{
      subjects: %{
        "Swift" => [pins.limit, pins.backup],
        "Billing" => [pins.interface],
        "Retry" => [pins.worker]
      },
      renames: [{"Lark", "Tern", pins.rename}, {"Tern", "Swift", pins.rename2}],
      dependencies: [{"Billing", "Swift"}, {"Retry", "Billing"}]
    }

    %{
      grant: grant,
      authorize: authorize,
      pins: pins,
      links: links,
      manager: name,
      root: root,
      control: control
    }
  end

  defp remember(grant, id, text, supersedes \\ []) do
    entry = Entry.new(:user, %{"text" => text})

    {:ok, _} =
      Episodes.put(grant, %{id: id, supersedes: supersedes}, [
        {"user-" <> id, entry, %{kind: :decision, excerpt: text}}
      ])

    {:ok, [pin]} = Episodes.search(grant, %{id: id})
    pin
  end

  defp publish(c, version \\ 1) do
    RelationsMemory.project(c.manager, c.grant, c.links, version: version, authorize: c.authorize)
  end

  defp lookup(c, index, relation, subject, hops \\ 3) do
    RelationsMemory.candidates(index, c.grant, %{relation: relation, subject: subject, hops: hops})
  end

  defp pins(c, keys), do: Enum.map(keys, &Map.take(c.pins[&1], ~w(key revision)))

  test "the retired injector cannot be mounted in a harness" do
    assert {:error, {RelationsMemory, :not_an_extension}} =
             Harness.assemble(Harness.new(), [RelationsMemory])

    refute function_exported?(RelationsMemory, :apply, 2)
    refute Code.ensure_loaded?(RelationsMemory.Capture)
    refute Code.ensure_loaded?(RelationsMemory.Receipts)
  end

  test "current citations, verified rename lineage and reverse dependencies survive a reopen",
       c do
    assert {:ok, index} = publish(c)
    assert {:ok, ^index} = publish(c)
    refute inspect(index) =~ "quartz"
    assert :ok = Stores.close(c.manager, index.partition)
    assert {:ok, current} = lookup(c, index, :current, "lark")
    assert current == pins(c, [:limit, :backup])
    assert {:ok, path} = lookup(c, index, :lineage, "Lark")
    assert path == pins(c, [:rename, :rename2, :limit, :backup])
    assert {:ok, evidence} = Episodes.fetch(c.grant, path)
    assert hd(evidence)["excerpt"] =~ "Tern"
    assert {:ok, direct} = lookup(c, index, :impact, "Swift", 1)
    assert direct == pins(c, [:interface])
    assert {:ok, all} = lookup(c, index, :impact, "Lark")
    assert all == pins(c, [:interface, :worker])
    assert {:ok, deps} = lookup(c, index, :dependencies, "Retry")
    assert deps == pins(c, [:interface, :limit, :backup])
    assert {:ok, []} = lookup(c, index, :current, "unknown")
    assert {:ok, []} = lookup(c, index, :current, "x'}) MATCH (n) RETURN n //")
    assert {:error, :invalid_query} = lookup(c, index, :impact, "Swift", 50)
  end

  test "the whole partition and its version must be authorized before opening any graph", c do
    Agent.update(c.control, &%{&1 | permission: :deny})
    assert {:error, :unauthorized} = publish(c)
    assert File.ls!(c.root) == []
    Agent.update(c.control, &%{&1 | permission: :allow, hidden: c.pins.worker["key"]})
    assert {:error, :unauthorized} = publish(c)
    assert File.ls!(c.root) == []
    Agent.update(c.control, &%{&1 | hidden: nil})
    {:ok, index} = publish(c)
    :ok = Stores.close(c.manager, index.partition)
    {:ok, _} = Stores.open(c.manager, "occupied")
    assert {:error, :busy} = lookup(c, index, :current, "Swift")
    Agent.update(c.control, &%{&1 | permission: :pending})
    assert {:error, :capture_pending} = lookup(c, index, :current, "Swift")
    Agent.update(c.control, &%{&1 | permission: :allow, ready: false})
    assert {:error, :capture_pending} = lookup(c, index, :current, "Swift")
    Agent.update(c.control, &%{&1 | ready: true, hidden: c.pins.worker["key"]})
    assert {:error, :unauthorized} = lookup(c, index, :current, "Swift")

    for grant <- [%{c.grant | epoch: "retired"}, %{c.grant | scope: "elsewhere"}] do
      assert {:error, :unauthorized} = lookup(%{c | grant: grant}, index, :current, "Swift")
    end
  end

  test "corrections and withdrawals invalidate every path until a newer projection commits", c do
    {:ok, index} = publish(c)
    updated = remember(c.grant, "limit", "Use jade.", [c.pins.limit["episode_revision"]])
    assert {:error, :stale} = lookup(c, index, :current, "Lark")
    corrected = put_in(c, [:links, :subjects, "Swift"], [updated])
    assert {:error, :conflict} = publish(corrected, 1)
    assert {:ok, current} = publish(corrected, 2)
    assert {:error, :stale} = publish(corrected, 1)
    assert {:ok, [ref]} = lookup(c, current, :current, "Lark")
    assert ref == Map.take(updated, ~w(key revision))
    assert :ok = Episodes.forget(c.grant, updated["episode_revision"])
    assert {:error, :stale} = lookup(c, current, :current, "Lark")
    assert {:error, :stale} = lookup(c, current, :impact, "Billing")
  end

  test "invalid paths and mixed bindings do not create a graph", c do
    for links <- [
          %{c.links | renames: [{"Tern", "Tern", c.pins.rename}]},
          %{c.links | renames: [{"X", "Y", c.pins.rename}, {"Y", "X", c.pins.rename2}]},
          %{c.links | dependencies: [{"Missing", "Swift"}]},
          %{c.links | subjects: %{"Swift" => []}},
          %{c.links | subjects: %{"Swift" => [%{"key" => "wrong"}]}},
          %{c.links | renames: [{"A", "Swift", c.pins.rename}, {"a", "Billing", c.pins.rename2}]}
        ] do
      assert {:error, :invalid_projection} = publish(%{c | links: links})
    end

    assert File.ls!(c.root) == []
  end

  test "a route must remain authorized through delivery, including its intermediate pins", c do
    {:ok, index} = publish(c)
    Agent.update(c.control, &Map.put(&1, :reads, 0))

    authorize = fn :read, "workspace", "one", 1 ->
      n = Agent.get_and_update(c.control, &{&1.reads, %{&1 | reads: &1.reads + 1}})
      if n == 0, do: :allow, else: :pending
    end

    assert {:error, :capture_pending} =
             lookup(c, %{index | authorize: authorize}, :current, "Lark")

    assert Agent.get(c.control, & &1.reads) == 2
    Agent.update(c.control, &%{&1 | hidden: c.pins.rename2["key"]})
    assert {:error, :unauthorized} = lookup(c, index, :current, "Lark")
  end

  test "single-node partitions and non-responsive authorizers fail safely", c do
    links = %{subjects: %{"Swift" => [c.pins.limit]}}
    assert {:ok, index} = publish(%{c | links: links})

    assert {:ok, [current]} =
             RelationsMemory.candidates(index, c.grant, %{subject: " SWIFT ", relation: :current})

    assert [current] == pins(c, [:limit])
    assert {:ok, []} = lookup(c, index, :impact, "Swift")
    assert {:error, :invalid_query} = lookup(c, index, :current, " ")

    assert {:error, :unavailable} =
             lookup(c, %{index | manager: :missing_manager}, :current, "Swift")

    offline = fn _, _, _, _ -> exit(:closed) end
    assert {:error, :unavailable} = lookup(c, %{index | authorize: offline}, :current, "Swift")

    for denied <- [:fetch, :search] do
      grant = %{c.grant | authorize: fn op, _ -> if op == denied, do: :deny, else: :allow end}
      assert {:error, :unauthorized} = lookup(%{c | grant: grant}, index, :current, "Swift")
    end
  end

  test "malformed batches and excessive depth are rejected before allocating storage", c do
    for links <- [
          %{subjects: %{"Swift" => nil}},
          %{subjects: %{"Swift" => [Map.put(c.pins.limit, "collection", "other")]}},
          %{subjects: %{"Swift" => [c.pins.limit, c.pins.limit]}},
          %{
            c.links
            | renames: [
                {"Gull", "Jay", c.pins.rename},
                {"Jay", "Lark", c.pins.rename} | c.links.renames
              ]
          },
          %{c.links | dependencies: [{"Swift", "Swift"}]},
          %{c.links | dependencies: [{"Billing", "Lark"}]},
          %{c.links | dependencies: [{"Billing", "Swift"}, {"Billing", "Swift"}]},
          %{subjects: Map.new(1..65, &{Integer.to_string(&1), [c.pins.limit]})}
        ] do
      assert {:error, :invalid_projection} = publish(%{c | links: links})
    end

    assert File.ls!(c.root) == []
  end

  test "a fixed public directory can only open one provisioned route in the verified scope", c do
    routes = [{"p", "billing", ["swift"]}, {"q", "other", ["swift"]}, {"p", "queue", ["jobs"]}]

    for text <- ["jobs swift", "unrelated"] do
      assert {:error, :no_match} =
               RelationsMemory.Route.open(
                 c.manager,
                 routes,
                 {"p", "e"},
                 Entry.new(:user, %{"text" => text})
               )
    end

    assert File.ls!(c.root) == []

    assert {:ok, "billing", "e", graph} =
             RelationsMemory.Route.open(
               c.manager,
               routes,
               {"p", "e"},
               Entry.new(:user, %{"text" => "Swift updates"})
             )

    assert Process.alive?(graph)
    assert {:error, :capacity} = Stores.open(c.manager, "other")
  end

  test "old versions cannot answer after a replacement even when their sources remain live", c do
    {:ok, old} = publish(c)
    updated = put_in(c, [:links, :renames], [])
    {:ok, latest} = publish(updated, 2)
    assert {:error, :stale} = lookup(c, old, :current, "Lark")
    assert {:ok, []} = lookup(c, latest, :current, "Lark")
    assert {:ok, [_ | _]} = lookup(c, latest, :current, "Swift")
    short = %{c | grant: %{c.grant | max_results: 1}}
    assert {:error, :over_budget} = lookup(short, latest, :current, "Swift")
  end
end
