# SPDX-FileCopyrightText: 2026 Luke Galea
# SPDX-License-Identifier: MIT

defmodule AshAgent.EffectsTest do
  @moduledoc false
  use ExUnit.Case, async: true

  import Spark.Test

  alias AshAgent.Effects.{Effect, Info}
  alias AshAgent.Test.Credential
  alias Spark.Error.DslError

  describe "Info" do
    test "reads a declaration by action name or action struct" do
      activate = Info.effect(Credential, :activate)

      assert %Effect{
               kind: :edit,
               read_only?: false,
               destructive?: false,
               idempotent?: true,
               open_world?: true,
               approval: :four_eyes,
               approver_role: :credentialing_committee,
               approval_expires_in: [days: 3],
               intent: :execute,
               reconcile_with: :lookup_activation,
               preconditions: [:clinician_id]
             } = activate

      assert Info.effect(Credential, Ash.Resource.Info.action(Credential, :activate)) == activate
      assert Enum.map(Info.effects(Credential), & &1.name) == [:read, :activate]
    end

    test "an undeclared action answers nil" do
      assert Info.effect(Credential, :suspend) == nil
      refute Info.declared?(Credential, :suspend)
      assert Info.declared?(Credential, :read)
    end

    test "a resource without the extension declares nothing" do
      assert Info.effects(AshAgent.Test.Clinician) == []
      refute Info.uses_effects?(AshAgent.Test.Clinician)
      assert Info.uses_effects?(Credential)
    end

    test "hints left out take MCP's defaults, and approval defaults to :none" do
      defaults = %Effect{name: :x, kind: :other}
      declared = Info.effect(Credential, :read)

      assert {defaults.destructive?, defaults.idempotent?, defaults.open_world?} ==
               {true, false, true}

      refute defaults.read_only?
      assert declared.destructive?
      assert declared.approval == :none
      assert declared.preconditions == []
    end

    test "to_map/1 is a string-keyed snapshot of the declaration" do
      assert Effect.to_map(Info.effect(Credential, :activate)) == %{
               "action" => "activate",
               "kind" => "edit",
               "read_only" => false,
               "destructive" => false,
               "idempotent" => true,
               "open_world" => true,
               "approval" => "four_eyes",
               "approver_role" => "credentialing_committee",
               "approval_expires_in" => %{"days" => 3},
               "intent" => "execute",
               "reconcile_with" => "lookup_activation",
               "preconditions" => ["clinician_id"]
             }
    end

    test "to_map/1 names a posture floor only when one is declared, so other digests hold" do
      floored = %{Info.effect(Credential, :activate) | posture_floor?: true}

      assert Effect.to_map(floored)["posture_floor"] == true
      refute Map.has_key?(Effect.to_map(Info.effect(Credential, :activate)), "posture_floor")
    end

    test "Info reads needs and fails" do
      defmodule Elixir.AshAgent.EffectsTest.World do
        use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

        effects do
          action :ship, kind: :execute, needs: [:clock, :http], fails: [RuntimeError]
        end

        actions do
          action :ship, :string do
            run fn _input, _context -> {:ok, "shipped"} end
          end
        end

        attributes do
          uuid_primary_key :id
        end
      end

      assert Info.effect(Elixir.AshAgent.EffectsTest.World, :ship).needs == [:clock, :http]
      assert Info.effect(Elixir.AshAgent.EffectsTest.World, :ship).fails == [RuntimeError]
    end

    test "to_map/1 names needs and fails only when declared, so other digests hold" do
      effect = Info.effect(Credential, :activate)
      refute Map.has_key?(Effect.to_map(effect), "needs")
      refute Map.has_key?(Effect.to_map(effect), "fails")

      world = %{effect | needs: [:clock], fails: [RuntimeError]}
      assert Effect.to_map(world)["needs"] == ["clock"]
      assert Effect.to_map(world)["fails"] == ["Elixir.RuntimeError"]
    end
  end

  describe "compile-time verification" do
    # Spark reports verifier errors as compile diagnostics, which is what fails a
    # `mix compile --warnings-as-errors` build. This compiles a real source file
    # the way mix does and reads the diagnostics back.
    @tag :tmp_dir
    test "read_only? on a non-read action fails the build", %{tmp_dir: tmp_dir} do
      source = Path.join(tmp_dir, "read_only_update.ex")

      File.write!(source, """
      defmodule AshAgent.EffectsTest.CompiledReadOnlyUpdate do
        use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

        effects do
          action :suspend, kind: :edit, read_only?: true
        end

        actions do
          update :suspend
        end

        attributes do
          uuid_primary_key :id
        end
      end
      """)

      {{:ok, modules, diagnostics}, _stderr} = compile(source)
      assert AshAgent.EffectsTest.CompiledReadOnlyUpdate in modules

      # Verification-phase diagnostics: `mix compile --warnings-as-errors`
      # fails on any of them.
      assert [%{severity: :warning, message: message}] =
               Enum.filter(diagnostics.runtime_warnings, &(&1.message =~ "Spark.Error.DslError"))

      assert message =~ "declares :suspend read_only?: true, but it is a :update action"
    end

    test "read_only? on a non-read action fails compilation" do
      error =
        assert_dsl_error %DslError{path: [:effects, :action, :suspend]} do
          defmodule Elixir.AshAgent.EffectsTest.ReadOnlyUpdate do
            use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

            effects do
              action :suspend, kind: :edit, read_only?: true
            end

            actions do
              update :suspend
            end

            attributes do
              uuid_primary_key :id
            end
          end
        end

      assert error.message =~ "read_only?: true, but it is a :update action"
    end

    test "read_only? on a generic action fails compilation" do
      error =
        assert_dsl_error %DslError{} do
          defmodule Elixir.AshAgent.EffectsTest.ReadOnlyGeneric do
            use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

            effects do
              action :lookup, kind: :search, read_only?: true
            end

            actions do
              action :lookup, :boolean do
                run fn _input, _context -> {:ok, true} end
              end
            end
          end
        end

      assert error.message =~ "it is a :action action"
    end

    test "a declaration for an action the resource does not have fails compilation" do
      error =
        assert_dsl_error %DslError{} do
          defmodule Elixir.AshAgent.EffectsTest.UnknownAction do
            use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

            effects do
              action :archive, kind: :edit
            end

            actions do
              defaults [:read]
            end

            attributes do
              uuid_primary_key :id
            end
          end
        end

      assert error.message =~ ":archive, which is not an action"
    end

    test "four-eyes approval needs an approver role" do
      error =
        assert_dsl_error %DslError{} do
          defmodule Elixir.AshAgent.EffectsTest.FourEyesNoRole do
            use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

            effects do
              action :suspend, kind: :edit, approval: :four_eyes
            end

            actions do
              update :suspend
            end

            attributes do
              uuid_primary_key :id
            end
          end
        end

      assert error.message =~ "approval: :four_eyes without an approver_role"
    end

    test "a posture floor is accepted only on a four-eyes approval" do
      error =
        assert_dsl_error %DslError{path: [:effects, :action, :suspend]} do
          defmodule Elixir.AshAgent.EffectsTest.FloorOnConfirm do
            use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

            effects do
              action :suspend, kind: :edit, approval: :confirm, posture_floor?: true
            end

            actions do
              update :suspend
            end

            attributes do
              uuid_primary_key :id
            end
          end
        end

      assert error.message =~
               "posture_floor?: true, which is accepted only with approval: :four_eyes"
    end

    test "asks_when_tainted is accepted only without an approval" do
      error =
        assert_dsl_error %DslError{path: [:effects, :action, :suspend]} do
          defmodule Elixir.AshAgent.EffectsTest.AsksOnConfirm do
            use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

            effects do
              action :suspend, kind: :edit, approval: :confirm, asks_when_tainted?: true
            end

            actions do
              update :suspend
            end

            attributes do
              uuid_primary_key :id
            end
          end
        end

      assert error.message =~
               "asks_when_tainted?: true, which is accepted only with approval: :none"
    end

    test "a migration without an approval, or an access change that only reads, fails compilation" do
      errors =
        dsl_errors do
          defmodule Elixir.AshAgent.EffectsTest.WeakMigration do
            use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

            effects do
              action :rebuild, kind: :execute, migration?: true
              action :list, kind: :read, read_only?: true, changes_access?: true
            end

            actions do
              action :rebuild, :boolean do
                run fn _input, _context -> {:ok, true} end
              end

              read :list
            end

            attributes do
              uuid_primary_key :id
            end
          end
        end

      assert [{AshAgent.EffectsTest.WeakMigration, [first, second]}] = errors
      assert first.message =~ "migration?: true with approval: :none"
      assert second.message =~ "changes_access?: true with read_only?: true"
    end

    test "Info and to_map report both flags, written only when set" do
      assert Info.changes_access?(AshAgent.Test.CredentialCheck, :grant_access)
      refute Info.changes_access?(AshAgent.Test.CredentialCheck, :record)
      assert Info.migration?(AshAgent.Test.CredentialCheck, :rebuild_index)
      refute Info.migration?(AshAgent.Test.CredentialCheck, :grant_access)

      grant = Info.effect(AshAgent.Test.CredentialCheck, :grant_access)
      assert Effect.to_map(grant)["changes_access"] == true
      refute Map.has_key?(Effect.to_map(grant), "migration")
      refute Map.has_key?(Effect.to_map(Info.effect(Credential, :activate)), "changes_access")
    end

    test "an approver role or expiry without an approval fails compilation" do
      errors =
        dsl_errors do
          defmodule Elixir.AshAgent.EffectsTest.RoleNoApproval do
            use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

            effects do
              action :suspend,
                kind: :edit,
                approver_role: :committee,
                approval_expires_in: [hours: 4]
            end

            actions do
              update :suspend
            end

            attributes do
              uuid_primary_key :id
            end
          end
        end

      assert [{AshAgent.EffectsTest.RoleNoApproval, [_, _] = errors}] = errors
      assert Enum.all?(errors, &(&1.message =~ "with approval: :none"))
    end

    test "reconcile_with must name a read or generic action" do
      errors =
        dsl_errors do
          defmodule Elixir.AshAgent.EffectsTest.BadReconcile do
            use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

            effects do
              action :activate, kind: :edit, reconcile_with: :suspend
              action :suspend, kind: :edit, reconcile_with: :missing
            end

            actions do
              update :activate
              update :suspend
            end

            attributes do
              uuid_primary_key :id
            end
          end
        end

      assert [{_module, [update, missing]}] = errors
      assert update.message =~ "a :update action"
      assert missing.message =~ ":missing, which is not an action"
    end

    test "preconditions must be inputs of the action" do
      error =
        assert_dsl_error %DslError{} do
          defmodule Elixir.AshAgent.EffectsTest.BadPrecondition do
            use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

            effects do
              action :activate, kind: :edit, preconditions: [:clinician_id]
            end

            actions do
              update :activate
            end

            attributes do
              uuid_primary_key :id
            end
          end
        end

      assert error.message =~ "precondition :clinician_id, which is not an input"
    end

    test "an action is declared at most once" do
      error =
        assert_dsl_error %DslError{} do
          defmodule Elixir.AshAgent.EffectsTest.Twice do
            use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

            effects do
              action :read, kind: :read
              action :read, kind: :search
            end

            actions do
              defaults [:read]
            end

            attributes do
              uuid_primary_key :id
            end
          end
        end

      assert error.message =~ "duplicate"
    end

    test "a need outside the closed set fails compilation" do
      # The option's schema type rejects the value at entity build, before any
      # verifier runs, so the raise happens inside `defmodule` itself.
      assert_raise Spark.Error.DslError,
                   ~r/expected one of \[:clock, :random, :http, :llm, :fs, :tasks\], got: :nope/,
                   fn ->
                     defmodule Elixir.AshAgent.EffectsTest.UnknownNeed do
                       use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

                       effects do
                         action :suspend, kind: :edit, needs: [:nope]
                       end

                       actions do
                         update :suspend
                       end

                       attributes do
                         uuid_primary_key :id
                       end
                     end
                   end
    end

    test "a read-only action never needs :tasks" do
      error =
        assert_dsl_error %DslError{path: [:effects, :action, :archive]} do
          defmodule Elixir.AshAgent.EffectsTest.ReadOnlyNeed do
            use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

            effects do
              action :archive, kind: :read, read_only?: true, needs: [:tasks]
            end

            actions do
              read :archive
            end

            attributes do
              uuid_primary_key :id
            end
          end
        end

      assert error.message =~ "read_only? and needs :tasks"
    end

    test "a read-only action may need :fs — reading files is read-only" do
      # accepted with this narrowing, 2026-12-31: an honest declaration of the
      # files a read reads beats a silent gap
      refute_dsl_errors do
        defmodule Elixir.AshAgent.EffectsTest.ReadOnlyFs do
          use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

          effects do
            action :snapshot, kind: :read, read_only?: true, needs: [:fs]
          end

          actions do
            read :snapshot
          end

          attributes do
            uuid_primary_key :id
          end
        end
      end
    end

    test "a non-read-only action with needs compiles cleanly" do
      # regression: the verifier's needs clauses once matched only the empty and
      # read-only cases, so a plain `needs` declaration crashed verification
      refute_dsl_errors do
        defmodule Elixir.AshAgent.EffectsTest.PlainNeeds do
          use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

          effects do
            action :sync, kind: :execute, needs: [:http]
          end

          actions do
            action :sync, :string do
              run fn _input, _context -> {:ok, "synced"} end
            end
          end

          attributes do
            uuid_primary_key :id
          end
        end
      end
    end

    test "a fails entry that does not define exception/1 fails compilation" do
      error =
        assert_dsl_error %DslError{path: [:effects, :action, :suspend]} do
          defmodule Elixir.AshAgent.EffectsTest.FailsNotException do
            use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

            effects do
              action :suspend, kind: :edit, fails: [String]
            end

            actions do
              update :suspend
            end

            attributes do
              uuid_primary_key :id
            end
          end
        end

      assert error.message =~ "does not define exception/1"
    end

    test "a declaration with needs and fails compiles cleanly" do
      refute_dsl_errors do
        refute_dsl_warnings do
          defmodule Elixir.AshAgent.EffectsTest.ValidWorld do
            use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

            effects do
              action :sync,
                kind: :execute,
                needs: [:clock, :http],
                fails: [RuntimeError],
                approval: :confirm
            end

            actions do
              action :sync, :string do
                run fn _input, _context -> {:ok, "synced"} end
              end
            end

            attributes do
              uuid_primary_key :id
            end
          end
        end
      end
    end

    test "a valid declaration compiles cleanly" do
      refute_dsl_errors do
        defmodule Elixir.AshAgent.EffectsTest.Valid do
          use Ash.Resource, domain: nil, extensions: [AshAgent.Effects]

          effects do
            action :read, kind: :read, read_only?: true, open_world?: false
            action :activate, kind: :edit, approval: :confirm
          end

          actions do
            defaults [:read]
            update :activate
          end

          attributes do
            uuid_primary_key :id
          end
        end
      end
    end
  end

  describe "AshAgent.Effects.Domain" do
    test "an undeclared tool on a resource that declares effects fails compilation" do
      error =
        assert_dsl_error %DslError{path: [:tools, :suspend_credential]} do
          defmodule Elixir.AshAgent.EffectsTest.GovernedTools do
            use Ash.Domain,
              extensions: [AshAi, AshAgent.Effects.Domain],
              validate_config_inclusion?: false

            resources do
              resource AshAgent.Test.Credential
            end

            tools do
              tool(:list_credentials, AshAgent.Test.Credential, :read)
              tool(:activate_credential, AshAgent.Test.Credential, :activate)
              tool(:suspend_credential, AshAgent.Test.Credential, :suspend)
            end
          end
        end

      assert error.message =~ "AshAgent.Test.Credential.suspend"
      assert error.message =~ "declares effects"
    end

    test "an undeclared tool on a resource without the extension warns" do
      {message, _location} =
        assert_dsl_warning do
          defmodule Elixir.AshAgent.EffectsTest.UndeclaredTools do
            use Ash.Domain,
              extensions: [AshAi, AshAgent.Effects.Domain],
              validate_config_inclusion?: false

            resources do
              resource AshAgent.Test.Clinician
            end

            tools do
              tool(:list_clinicians, AshAgent.Test.Clinician, :read)
            end
          end
        end

      assert message =~ "tool :list_clinicians exposes AshAgent.Test.Clinician.read"
    end

    test "declared tools compile without errors or warnings" do
      refute_dsl_warnings do
        refute_dsl_errors do
          defmodule Elixir.AshAgent.EffectsTest.DeclaredTools do
            use Ash.Domain,
              extensions: [AshAi, AshAgent.Effects.Domain],
              validate_config_inclusion?: false

            resources do
              resource AshAgent.Test.Credential
            end

            tools do
              tool(:list_credentials, AshAgent.Test.Credential, :read)
              tool(:activate_credential, AshAgent.Test.Credential, :activate)
            end
          end
        end
      end
    end
  end

  defp compile(source) do
    ExUnit.CaptureIO.with_io(:stderr, fn ->
      Kernel.ParallelCompiler.compile([source], return_diagnostics: true)
    end)
  end
end
