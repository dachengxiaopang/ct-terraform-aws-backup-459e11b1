module "aws_backup_example" {
  source = "../.."

  # Backup Plan configuration
  plan_name = "organization_backup_plan"

  # Vault configuration
  vault_name         = "organization_backup_vault"
  min_retention_days = 7
  max_retention_days = 365

  rules = [
    {
      name                     = "critical_systems"
      target_vault_name        = "critical_systems_vault"
      schedule                 = "cron(0 5 ? * * *)"
      start_window             = 480
      completion_window        = 561
      enable_continuous_backup = false
      lifecycle = {
        cold_storage_after = 30
        delete_after       = 365
      }
      recovery_point_tags = {
        Environment = "prod"
        Criticality = "high"
      }
      copy_actions = [
        {
          destination_vault_arn = "arn:aws:backup:us-east-1:123456789012:backup-vault:secondary_vault"
          lifecycle = {
            cold_storage_after = 30
            delete_after       = 365
          }
        }
      ]
    },
    {
      name                     = "standard_systems"
      target_vault_name        = "standard_systems_vault"
      schedule                 = "cron(0 5 ? * * *)"
      start_window             = 480
      completion_window        = 561
      enable_continuous_backup = false
      lifecycle = {
        delete_after = 90
      }
      recovery_point_tags = {
        Environment = "prod"
        Criticality = "standard"
      }
      copy_actions = [
        {
          destination_vault_arn = "arn:aws:backup:us-east-1:123456789012:backup-vault:secondary_vault"
          lifecycle = {
            delete_after = 90
          }
        }
      ]
    }
  ]

  # Selection configuration
  # NOTE: The key MUST be "selection_tags" (plural, list of objects).
  # Using "selection_tag" (singular) will be silently ignored — the selection
  # would be created without any tag filters, potentially matching unintended resources.
  selections = [
    {
      name = "critical_systems"
      # selection_tags is a LIST; multiple tags are ANDed together.
      selection_tags = [
        {
          type  = "STRINGEQUALS"
          key   = "Criticality"
          value = "high"
        }
      ]
    },
    {
      name = "standard_systems"
      selection_tags = [
        {
          type  = "STRINGEQUALS"
          key   = "Criticality"
          value = "standard"
        }
      ]
    }
  ]

  tags = {
    Environment = "prod"
    Project     = "organization_backup"
  }
}
