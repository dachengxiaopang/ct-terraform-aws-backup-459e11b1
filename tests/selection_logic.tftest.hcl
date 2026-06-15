# Native Terraform tests for selection / rule resolution logic.
#
# Purpose: lock down the "looks configured but silently does nothing" behaviors
# documented in docs/SELECTION_AND_RULES.md.
#
# These tests are OFFLINE and need NO AWS credentials:
#   - mock_provider generates fake values for all aws resources/data sources
#   - every run uses `command = plan`, so nothing is created in AWS
#
# Requirements: Terraform >= 1.7 (for mock_provider).
# Run with:    terraform test
#
# NOTE on vault names: the module rejects names containing
# test/temp/delete/remove/default (main.tf:5). All names below avoid those words.

mock_provider "aws" {}

variables {
  enabled = true
  # Pass an explicit role ARN so the module does NOT create an IAM role
  # (iam.tf: create_iam_resources = enabled && iam_role_arn == null).
  # This keeps the planned resource set deterministic across runs.
  iam_role_arn = "arn:aws:iam::123456789012:role/backup-svc"
}

# ----------------------------------------------------------------------------
# Section 1 (doc): var.plans is a hard switch.
# When var.plans is non-empty, ALL legacy top-level inputs are silently ignored.
# ----------------------------------------------------------------------------
run "plans_switch_disables_legacy_inputs" {
  command = plan

  variables {
    vault_name = "switch-vault"

    # Legacy inputs below MUST be ignored because plans is set:
    rule_name           = "legacy-rule"
    rule_schedule       = "cron(0 5 ? * * *)"
    selection_name      = "legacy-selection"
    selection_resources = ["*"]

    # plans path (the only thing that takes effect):
    plans = {
      p1 = {
        name = "p1"
        rules = [{
          name      = "r1"
          schedule  = "cron(0 5 ? * * *)"
          lifecycle = { delete_after = 30 }
        }]
        selections = {
          s1 = { resources = ["*"] }
        }
      }
    }
  }

  assert {
    condition     = length(aws_backup_selection.ab_selection) == 0
    error_message = "Legacy single selection must NOT be created when var.plans is set."
  }
  assert {
    condition     = length(aws_backup_plan.ab_plan) == 0
    error_message = "Legacy single plan must NOT be created when var.plans is set."
  }
  assert {
    condition     = length(aws_backup_plan.ab_plans) == 1
    error_message = "Exactly one plan should be created from var.plans."
  }
  assert {
    condition     = length(aws_backup_selection.plan_selections) == 1
    error_message = "Exactly one plan selection should be created from plans[*].selections."
  }
}

# ----------------------------------------------------------------------------
# Section 8 (doc): empty-selection trap.
# selection_resources without selection_name creates NOTHING (no error).
# ----------------------------------------------------------------------------
run "legacy_selection_without_name_creates_nothing" {
  command = plan

  variables {
    vault_name    = "legacy-vault"
    rule_name     = "daily"
    rule_schedule = "cron(0 5 ? * * *)"

    # resources set, but selection_name omitted -> ab_selection count == 0
    selection_resources = ["*"]
  }

  assert {
    condition     = length(aws_backup_selection.ab_selection) == 0
    error_message = "Without selection_name, the legacy single selection must not be created."
  }
  assert {
    condition     = length(aws_backup_plan.ab_plan) == 1
    error_message = "The legacy plan should still be created from rule_name."
  }
}

# Positive control: with selection_name present, the selection IS created.
run "legacy_selection_with_name_is_created" {
  command = plan

  variables {
    vault_name          = "legacy-vault"
    rule_name           = "daily"
    rule_schedule       = "cron(0 5 ? * * *)"
    selection_name      = "prod-selection"
    selection_resources = ["*"]
  }

  assert {
    condition     = length(aws_backup_selection.ab_selection) == 1
    error_message = "With selection_name + plans empty, the legacy single selection must be created."
  }
}

# ----------------------------------------------------------------------------
# Section 3 (doc): var.backup_selections does NOT create any aws_backup_selection.
# Without enable_org_policy it is completely inert (feeds only org policy + VSS check).
# ----------------------------------------------------------------------------
run "backup_selections_alone_creates_nothing" {
  command = plan

  variables {
    vault_name = "orgless-vault"

    # The misleading variable: looks like it defines selections, but creates none.
    backup_selections = {
      databases = { resources = ["*"] }
    }
    # enable_org_policy intentionally left at default (false)
  }

  assert {
    condition     = length(aws_backup_selection.ab_selection) == 0
    error_message = "backup_selections must not create the legacy single selection."
  }
  assert {
    condition     = length(aws_backup_selection.ab_selections) == 0
    error_message = "backup_selections must not create legacy multi selections."
  }
  assert {
    condition     = length(aws_backup_selection.plan_selections) == 0
    error_message = "backup_selections must not create plan selections."
  }
  assert {
    condition     = length(aws_organizations_policy.backup_policy) == 0
    error_message = "Without enable_org_policy, no organizations policy should be created."
  }
}

# ----------------------------------------------------------------------------
# Section 6 (doc): selection_tags (ListOfTags, OR) and selection_conditions
# (Conditions, AND) can coexist on one selection. Both blocks render into a
# single aws_backup_selection. (AWS OR/AND semantics are explained in the doc;
# plan can only verify the resource is produced.)
# ----------------------------------------------------------------------------
run "tags_and_conditions_coexist_on_one_selection" {
  command = plan

  variables {
    vault_name          = "tagcond-vault"
    rule_name           = "daily"
    rule_schedule       = "cron(0 5 ? * * *)"
    selection_name      = "mixed-selection"
    selection_resources = ["*"]

    selection_tags = [
      { type = "STRINGEQUALS", key = "Backup", value = "true" }
    ]
    selection_conditions = {
      string_equals = {
        "aws:ResourceTag/Environment" = "prod"
      }
    }
  }

  assert {
    condition     = length(aws_backup_selection.ab_selection) == 1
    error_message = "A selection with both selection_tags and selection_conditions must still produce exactly one selection."
  }
}

# ----------------------------------------------------------------------------
# Section 7 (doc): cross-region copy_action does NOT create the destination vault.
# Only the source vault is managed by this module.
# ----------------------------------------------------------------------------
run "cross_region_copy_action_does_not_manage_destination_vault" {
  command = plan

  variables {
    vault_name = "dr-source-vault"

    rules = [{
      name     = "daily"
      schedule = "cron(0 5 ? * * *)"
      lifecycle = {
        cold_storage_after = 30
        delete_after       = 365
      }
      copy_actions = [{
        destination_vault_arn = "arn:aws:backup:us-west-2:123456789012:backup-vault:dr-vault"
        lifecycle = {
          cold_storage_after = 30
          delete_after       = 365
        }
      }]
    }]

    selection_name      = "dr-selection"
    selection_resources = ["*"]
  }

  assert {
    condition     = length(aws_backup_vault.ab_vault) == 1
    error_message = "Only the source vault should be managed; the copy_action destination vault is not created by this module."
  }
  assert {
    condition     = length(aws_backup_plan.ab_plan) == 1
    error_message = "The legacy plan carrying the copy_action should be created."
  }
}

# ----------------------------------------------------------------------------
# Section 4 (doc): rules are concatenated, NOT de-duplicated.
# Duplicate rule names pass `plan` (the module does not validate uniqueness);
# AWS rejects them only at apply time. This run documents that the module is
# permissive here on purpose.
# ----------------------------------------------------------------------------
run "duplicate_rule_names_are_not_deduplicated" {
  command = plan

  variables {
    vault_name    = "dup-vault"
    rule_name     = "daily"
    rule_schedule = "cron(0 5 ? * * *)"

    # Same name as the rule_name-derived rule -> two rules named "daily".
    rules = [{
      name      = "daily"
      schedule  = "cron(0 6 ? * * *)"
      lifecycle = { delete_after = 30 }
    }]
  }

  # plan succeeds (no module-level uniqueness check); the legacy plan is built.
  assert {
    condition     = length(aws_backup_plan.ab_plan) == 1
    error_message = "Plan should build even with duplicate rule names (uniqueness is enforced by AWS at apply, not by this module)."
  }
}

# ----------------------------------------------------------------------------
# Real validation: vault lock with min_retention_days > max_retention_days
# must fail the precondition on aws_backup_vault_lock_configuration.
# ----------------------------------------------------------------------------
run "vault_lock_min_greater_than_max_fails" {
  command = plan

  variables {
    vault_name         = "lock-vault"
    locked             = true
    min_retention_days = 100
    max_retention_days = 10
    # no rules / plans / selections needed to trigger the lock precondition
  }

  expect_failures = [
    aws_backup_vault_lock_configuration.ab_vault_lock_configuration,
  ]
}
