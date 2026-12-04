# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.Program.Schema do
  @moduledoc """
  The JSON Schema (draft 2020-12) of a tool program document, for a model's tool
  description or for constrained decoding. It describes the shape; names, scopes
  and FEEL are checked by `AshAgent.Program.Spec.parse/1`, which reports every
  problem with its path.
  """

  @id_pattern "^[a-z][a-z0-9_]{0,39}$"

  @doc "The schema, as a map with string keys."
  @spec schema() :: map()
  def schema do
    %{
      "$schema" => "https://json-schema.org/draft/2020-12/schema",
      "title" => "Tool program",
      "type" => "object",
      "required" => ["steps"],
      "additionalProperties" => false,
      "properties" => %{
        "inputs" => %{
          "type" => "object",
          "additionalProperties" => %{
            "type" => "object",
            "properties" => %{
              "type" => %{"enum" => AshAgent.Program.Spec.input_types()},
              "required" => %{"type" => "boolean"}
            }
          }
        },
        "steps" => %{
          "type" => "array",
          "minItems" => 1,
          "items" => %{"$ref" => "#/$defs/top_step"}
        }
      },
      "$defs" => defs()
    }
  end

  defp defs do
    feel = %{
      "type" => "string",
      "description" => "A FEEL expression; quote literal strings in FEEL."
    }

    values = %{"type" => "object", "additionalProperties" => true}
    body = %{"type" => "array", "minItems" => 1, "items" => %{"$ref" => "#/$defs/step"}}
    id = %{"type" => "string", "pattern" => @id_pattern}

    kinds = %{
      "tool" => {%{"tool" => %{"type" => "string"}, "args" => values}, ["tool"]},
      "map" =>
        {%{
           "over" => feel,
           "as" => id,
           "max" => %{"type" => "integer", "minimum" => 1, "maximum" => 10_000},
           "concurrency" => %{"type" => "integer", "minimum" => 1, "maximum" => 16},
           "steps" => body,
           "emit" => id
         }, ["over", "max", "steps"]},
      "filter" => {%{"over" => feel, "as" => id, "where" => feel}, ["over", "where"]},
      "reduce" => {%{"expr" => feel}, ["expr"]},
      "collect" => {%{"expr" => feel}, ["expr"]},
      "switch" =>
        {%{
           "cases" => %{
             "type" => "array",
             "minItems" => 1,
             "items" => %{
               "type" => "object",
               "required" => ["when", "steps"],
               "properties" => %{"when" => feel, "steps" => body, "emit" => id}
             }
           },
           "default" => %{
             "type" => "object",
             "required" => ["steps"],
             "properties" => %{"steps" => body, "emit" => id}
           }
         }, ["cases"]},
      "decide" => {%{"table" => %{"type" => "string"}, "inputs" => values}, ["table"]},
      "ask" => {%{"prompt" => %{"type" => "string"}, "value" => feel}, ["prompt"]},
      "program" => {%{"ref" => %{"type" => "string"}, "inputs" => values}, ["ref"]}
    }

    step_variants =
      Enum.map(kinds, fn {kind, {properties, required}} ->
        %{
          "type" => "object",
          "required" => ["id", "kind" | required],
          "properties" => Map.merge(properties, %{"id" => id, "kind" => %{"const" => kind}})
        }
      end)

    return = %{
      "type" => "object",
      "required" => ["kind", "value"],
      "properties" => %{"kind" => %{"const" => "return"}, "value" => feel}
    }

    %{
      "step" => %{"oneOf" => step_variants},
      "top_step" => %{"oneOf" => step_variants ++ [return]}
    }
  end
end
