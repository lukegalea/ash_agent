# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Span do
  @moduledoc """
  A Spark fragment for a span store: one finished span per row, in OpenTelemetry's shape, written
  once and never changed.

      defmodule MyClinic.Execution.Span do
        use Ash.Resource,
          domain: MyClinic.Execution.SpanStore,
          data_layer: AshPostgres.DataLayer,
          fragments: [AshAgent.Span]

        postgres do
          table "agent_spans"
          repo MyClinic.Repo
        end
      end

  ## What a span holds

  `trace_id` (32 lowercase hex characters) and `span_id` (16), as in a W3C `traceparent`,
  `parent_span_id`, `name`, `kind`, `start_us` and `end_us` (microseconds since the Unix epoch),
  `status` and `attributes`. Attribute names follow the OpenTelemetry GenAI semantic conventions
  where one exists (`AshAgent.OpenTelemetry`); anything else is namespaced by its source.

  ## Actions

    * `record` (create): adds a span.
    * `for_trace` (read): the spans of one `trace_id`, in the order they started.

  There is no update and no destroy.

  ## Keep the store in a domain of its own

  A capture that observes a host's actions also observes the actions that write its spans. Give
  the span resource a domain no capture attaches to, so it never records its own writes.

  ## What the fragment does not declare

  Tenancy, ownership, policies, the `postgres` block and its indexes (`trace_id` and
  `name, start_us` are what the actions read by), and the capture that fills it.
  """

  use Spark.Dsl.Fragment, of: Ash.Resource

  actions do
    defaults [:read]

    create :record do
      description "Write a finished span."

      accept [
        :trace_id,
        :span_id,
        :parent_span_id,
        :name,
        :kind,
        :start_us,
        :end_us,
        :status,
        :attributes
      ]
    end

    read :for_trace do
      description "The spans of one trace, in the order they started."

      argument :trace_id, :string, allow_nil?: false
      filter expr(trace_id == ^arg(:trace_id))
      prepare build(sort: [start_us: :asc])
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :trace_id, :string do
      public? true
      allow_nil? false
      constraints max_length: 32
    end

    attribute :span_id, :string do
      public? true
      allow_nil? false
      constraints max_length: 16
    end

    attribute :parent_span_id, :string do
      public? true
      constraints max_length: 16
    end

    attribute :name, :string do
      public? true
      allow_nil? false
      constraints max_length: 255
    end

    attribute :kind, :atom do
      public? true
      allow_nil? false
      default :internal
      constraints one_of: [:internal, :client, :server, :producer, :consumer]
    end

    attribute :start_us, :integer, public?: true, allow_nil?: false
    attribute :end_us, :integer, public?: true, allow_nil?: false

    attribute :status, :atom do
      public? true
      allow_nil? false
      default :ok
      constraints one_of: [:ok, :error, :unset]
    end

    attribute :attributes, :map, public?: true, allow_nil?: false, default: %{}
  end
end
