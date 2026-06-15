# -----------------------------------------------------------------------------
# Selection Edge Cases Example
# -----------------------------------------------------------------------------
# This example demonstrates correct handling of commonly misunderstood
# selection scenarios. Each plan below addresses a specific edge case with
# inline documentation explaining the correct behavior and common pitfalls.
#
# EDGE CASES COVERED:
#
# 1. Tags + Conditions on the same selection (AND semantics)
# 2. Exclusion via not_resources + negative conditions
# 3. Wildcard resources with tag-based filtering
# 4. Multiple selections on the same plan (no overlap confusion)
# 5. Cross-region copy with independent lifecycles
#
# For the error scenarios (duplicate rules, empty selections, wrong key names),
# the module now raises precondition errors at plan time. See:
#   - main.tf: duplicate rule name detection
#   - main.tf: plans-without-selections detection
#   - SELECTION_LOGIC.md: complete reference for all pitfalls
# -----------------------------------------------------------------------------

terraform {
  required_version = ">= 1.3.0"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = ">= 5.0"
    }
  }
}

provider "aws" {
  region = "us-east-1"
}

# =============================================================================
# SCENARIO 1: Tags + Conditions AND Semantics
# =============================================================================
#
# When BOTH selection_tags AND conditions are set on the same selection,
# AWS Backup ANDs them. A resource must satisfy ALL of:
#   - Every selection_tag filter
#   - Every condition (string_equals, string_not_equals, etc.)
#
# Common mistake: Assuming they are ORed — they are not.
# -----------------------------------------------------------------------------

module "tags_and_conditions" {
  source = "../.."

  vault_name = "edge-case-vault-1"
  plan_name  = "tags-and-conditions-plan"

  rule_name     = "daily-backup"
  rule_schedule = "cron(0 5 ? * * *)"

  # Single selection with BOTH tags AND conditions
  # Resource must match:
  #   selection_tags:  Environment=prod AND BackupRequired=true
  #   conditions:      ResourceType=Database AND NOT ExcludeFromBackup=true
  # Effective: resources tagged with ALL four criteria are backed up.
  selection_name = "prod-databases-strict"
  selection_resources = ["*"]

  selection_tags = [
    {
      type  = "STRINGEQUALS"
      key   = "Environment"
      value = "prod"
    },
    {
      type  = "STRINGEQUALS"
      key   = "BackupRequired"
      value = "true"
    }
  ]

  selection_conditions = {
    string_equals = {
      "aws:ResourceTag/ResourceType" = "Database"
    }
    string_not_equals = {
      "aws:ResourceTag/ExcludeFromBackup" = "true"
    }
  }
}

# =============================================================================
# SCENARIO 2: Exclusion via not_resources + Negative Conditions
# =============================================================================
#
# not_resources excludes specific ARNs. Negative conditions
# (string_not_equals, string_not_like) exclude by tag patterns.
# They work together — both are applied.
# -----------------------------------------------------------------------------

module "exclusion_patterns" {
  source = "../.."

  vault_name = "edge-case-vault-2"
  plan_name  = "exclusion-patterns-plan"

  rule_name     = "daily-backup-exclude"
  rule_schedule = "cron(0 5 ? * * *)"

  selection_name      = "all-except-excluded"
  selection_resources = ["arn:aws:ec2:us-east-1:*:instance/*"]

  # Exclude specific instances by ARN
  selection_not_resources = [
    "arn:aws:ec2:us-east-1:123456789012:instance/i-ephemeral01",
    "arn:aws:ec2:us-east-1:123456789012:instance/i-ephemeral02"
  ]

  # Additionally exclude by tag pattern
  selection_conditions = {
    string_not_equals = {
      "aws:ResourceTag/Environment" = "dev"
    }
    string_not_like = {
      "aws:ResourceTag/Name" = "test-*"
    }
  }

  # Tag filter: only include instances marked for backup
  selection_tags = [
    {
      type  = "STRINGEQUALS"
      key   = "BackupPolicy"
      value = "daily"
    }
  ]
}

# =============================================================================
# SCENARIO 3: Wildcard Resources + Tag Filtering
# =============================================================================
#
# resources = ["*"] combined with tag filters means:
#   "Back up ALL resources in the account that match these tags."
# This is a common pattern for tag-driven backup strategies.
#
# Common mistake: Thinking ["*"] overrides the tag filters — it does not.
# The wildcard just means "consider all resources"; tags still filter.
# -----------------------------------------------------------------------------

module "wildcard_with_tags" {
  source = "../.."

  vault_name = "edge-case-vault-3"
  plan_name  = "wildcard-tag-plan"

  rules = [
    {
      name     = "daily-all-tagged"
      schedule = "cron(0 5 ? * * *)"
      lifecycle = {
        delete_after = 30
      }
    }
  ]

  # Multiple selections using var.selections (legacy list form)
  # CRITICAL: Use "selection_tags" (plural, list) — NOT "selection_tag" (singular)
  selections = [
    {
      name      = "production-resources"
      resources = ["*"]
      # selection_tags is a LIST — multiple tags are ANDed
      selection_tags = [
        {
          type  = "STRINGEQUALS"
          key   = "Environment"
          value = "production"
        },
        {
          type  = "STRINGEQUALS"
          key   = "BackupEnabled"
          value = "true"
        }
      ]
    },
    {
      name      = "staging-critical"
      resources = ["*"]
      selection_tags = [
        {
          type  = "STRINGEQUALS"
          key   = "Environment"
          value = "staging"
        },
        {
          type  = "STRINGEQUALS"
          key   = "Criticality"
          value = "high"
        }
      ]
    }
  ]
}

# =============================================================================
# SCENARIO 4: Multi-Plan with Proper Selections
# =============================================================================
#
# In multi-plan mode, selections MUST be defined inside each plan.
# var.backup_selections does NOT create actual selections.
#
# Common mistake: Setting var.backup_selections and assuming plans
# automatically pick them up — they do not.
# -----------------------------------------------------------------------------

module "multi_plan_correct" {
  source = "../.."

  vault_name = "edge-case-vault-4"

  plans = {
    database_plan = {
      name = "database-backup-plan"
      rules = [
        {
          name     = "db-daily"
          schedule = "cron(0 3 ? * * *)"
          lifecycle = {
            cold_storage_after = 30
            delete_after       = 365
          }
          copy_actions = [
            {
              destination_vault_arn = "arn:aws:backup:us-west-2:123456789012:backup-vault:dr-vault"
              lifecycle = {
                # Copy lifecycle is INDEPENDENT of the source rule lifecycle.
                # Both source and copy transition to cold storage separately,
                # which can double cold storage costs.
                cold_storage_after = 30
                delete_after       = 365
              }
            }
          ]
        }
      ]
      # Selections MUST be inside the plan — not in var.backup_selections
      selections = {
        rds_instances = {
          resources = ["arn:aws:rds:us-east-1:*:db:*"]
          conditions = {
            string_equals = {
              "aws:ResourceTag/BackupRequired" = "true"
            }
            string_not_equals = {
              "aws:ResourceTag/Environment" = "dev"
            }
          }
        }
        dynamodb_tables = {
          resources = ["arn:aws:dynamodb:us-east-1:*:table/*"]
          selection_tags = [
            {
              type  = "STRINGEQUALS"
              key   = "BackupTier"
              value = "database"
            }
          ]
        }
      }
    }

    filesystem_plan = {
      name = "filesystem-backup-plan"
      rules = [
        {
          name     = "fs-daily"
          schedule = "cron(0 4 ? * * *)"
          lifecycle = {
            delete_after = 90
          }
        }
      ]
      selections = {
        efs_filesystems = {
          resources = ["arn:aws:elasticfilesystem:us-east-1:*:file-system/*"]
          conditions = {
            string_equals = {
              "aws:ResourceTag/BackupRequired" = "true"
            }
          }
        }
      }
    }
  }
}
