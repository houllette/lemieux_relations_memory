defmodule RelationsMemory.MixProject do
  use Mix.Project

  def project do
    [
      app: :lemieux_relations_memory,
      version: "0.1.0",
      elixir: "~> 1.20",
      description: "Authorized project memory for Lemieux with source-backed Relations recall",
      package: [
        licenses: ["Apache-2.0"],
        links: %{"GitHub" => "https://github.com/houllette/lemieux_relations_memory"},
        files: ~w(lib mix.exs README.md LICENSE NOTICE)
      ],
      deps: [
        lemieux(),
        {:relations,
         github: "houllette/relations", ref: "2a54f6518c8512ed82484d557ebd806abca99358"}
      ]
    ]
  end

  # The Lemieux compatibility job checks this pinned repository against
  # the candidate host. A production build always uses the published spec.
  defp lemieux do
    case {Mix.env(), System.get_env("LEMIEUX_EXTENSION_BASE")} do
      {:test, path} when is_binary(path) ->
        {:lemieux, path: path}

      _ ->
        {:lemieux, github: "houllette/lemieux", ref: "8ec304f9fb77a15f38196ccab044768e859d05d2"}
    end
  end
end
