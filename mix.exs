# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/lukegalea/ash_agent"

  @description """
  Governed invocations and durable agent runs for Ash Framework hosts: Spark
  fragments, an effects extension and host behaviours. The host supplies the base
  resource, data layer, tenancy, policies and triggers.
  """

  def project do
    [
      app: :ash_agent,
      version: @version,
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      aliases: aliases(),
      deps: deps(),
      docs: &docs/0,
      description: @description,
      package: package(),
      source_url: @source_url,
      homepage_url: @source_url,
      dialyzer: [
        plt_add_apps: [:mix, :ex_unit],
        plt_file: {:no_warn, "priv/plts/dialyzer.plt"},
        list_unused_filters: true
      ]
    ]
  end

  # test/support holds the test host: a plain Ash.Resource on Postgres that
  # stands in for an application consuming this package.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # The package owns no supervision tree. Workers come from the host's ash_oban
  # triggers and run on the host's Oban instance.
  def application do
    [extra_applications: [:logger]]
  end

  defp package do
    [
      name: :ash_agent,
      licenses: ["MIT"],
      maintainers: ["Luke Galea <luke@ideaforge.org>"],
      files: ~w(lib documentation usage-rules usage-rules.md CHANGELOG.md LICENSE
        LICENSE.license LICENSES README.md mix.exs .formatter.exs),
      links: %{"GitHub" => @source_url}
    ]
  end

  # The dependency list is the package boundary. Nothing from Phoenix, and no
  # application-specific package, may appear here or transitively:
  # scripts/check-boundary.sh fails CI if one does.
  defp deps do
    [
      {:ash, "~> 3.33"},
      {:spark, "~> 2.7"},
      # Configuration is read through `ScopedEnv.get_env/3`, which is
      # `Application.get_env/3` unless the host's test build turns on per-test
      # overrides. Not on Hex, so pinned to a tag.
      {:scoped_env, github: "lukegalea/scoped_env", tag: "v0.2.0"},
      {:ash_ai, "~> 1.3"},
      {:ash_state_machine, "~> 0.2"},
      {:ash_oban, "~> 0.9"},
      # The model client ash_ai's tool loop drives. ash_ai declares it optional; an
      # agent run's step calls the loop, so this package needs it.
      {:req_llm, "~> 1.28"},
      # The spans a step and an invocation are reported as (`AshAgent.OpenTelemetry`).
      {:telemetry, "~> 1.1"},
      # RFC 8785 canonical JSON, for digests of arguments and of a target's
      # declaration that must not depend on key order.
      {:jcs, "~> 0.2"},
      # Tool programs (`AshAgent.Program`): a model-written plan compiles to a Reactor
      # (module-backed steps only), and the glue between its steps is FEEL, the pure
      # expression language DMN tables already use.
      {:reactor, "~> 1.0"},
      {:boxic_feel, "~> 0.2"},
      # The test host's data layer. A consuming application brings its own.
      {:ash_postgres, "~> 2.14", only: [:dev, :test]},
      # A test host that encrypts what it stores (`AshAgent.Test.Sealed.Run`). The package
      # reaches it by name only, on a host that has it.
      {:ash_cloak, "~> 0.5", only: :test},
      # The SAT solver Ash's policy authorizer needs, for the test host's policies.
      {:simple_sat, "~> 0.1", only: :test},
      # Spark.Formatter, the formatter plugin, needs it.
      {:sourceror, "~> 1.7", optional: true},
      # `AshAgent.Install`, which a host calls from an Igniter task of its own.
      {:igniter, "~> 0.6", optional: true},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:mix_audit, ">= 0.0.0", only: [:dev, :test], runtime: false}
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "main",
      extras: [
        {"README.md", title: "Home"},
        "documentation/topics/what-is-built.md",
        "documentation/topics/what-the-host-supplies.md",
        "documentation/topics/approval-postures.md",
        "documentation/topics/the-review-packet.md",
        "documentation/topics/the-boundary.md",
        "documentation/adr/0001-bounded-delegation.md",
        "CHANGELOG.md"
      ],
      groups_for_extras: [
        Topics: ~r'documentation/topics',
        Decisions: ~r'documentation/adr'
      ]
    ]
  end

  defp aliases do
    # The test host's migrations are generated, never written by hand:
    # `MIX_ENV=test mix ash.codegen <name>` after changing a test resource.
    [credo: "credo --strict"]
  end
end
