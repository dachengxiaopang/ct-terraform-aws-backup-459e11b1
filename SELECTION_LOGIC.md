# Selection Logic Reference

This document explains how backup rules and selections are merged, evaluated,
and applied in this module. Understanding these interactions prevents silent
misconfiguration where a plan "looks configured" but actually backs up nothing.

## Table of Contents

- [Rule Merging](#rule-merging)
- [Selection Pathways](#selection-pathways)
- [Tag + Condition Interaction](#tag--condition-interaction)
- [Exclusion Logic](#exclusion-logic)
- [Cross-Region Copy](#cross-region-copy)
- [Common Pitfalls](#common-pitfalls)

---

## Rule Merging

The module supports two ways to define backup rules. They are **concatenated**
into a single list:

```
local.rules = concat(local.rule, var.rules)
```

| Source | Variable | Activation |
|--------|----------|------------|
| Legacy single rule | `var.rule_name` + `var.rule_*` | `var.rule_name != null` |
| Rules list | `var.rules` | `length(var.rules) > 0` |

### Duplicate Rule Names

If both pathways produce a rule with the same `name`, the module now raises
a precondition error. Without this check, AWS Backup would silently create
two independent backup jobs running on the same schedule.

**Multi-plan mode (`var.plans`)** bypasses this merge entirely — each plan
carries its own `rules` list, which is never combined with `local.rules`.

---

## Selection Pathways

The module has **three independent** `aws_backup_selection` resources. Only
one pathway is active at a time, determined by whether you use legacy mode
or multi-plan mode.

### Pathway 1: Legacy Single Selection (`ab_selection`)

```
Activated when:  var.selection_name != null AND var.plans is empty
Attaches to:     aws_backup_plan.ab_plan
```

Uses flat variables:

| Variable | Purpose |
|----------|---------|
| `var.selection_resources` | ARNs or wildcard patterns to include |
| `var.selection_not_resources` | ARNs or patterns to exclude |
| `var.selection_conditions` | Tag-based conditions (string_equals, etc.) |
| `var.selection_tags` | Tag filters (list of `{type, key, value}`) |

### Pathway 2: Legacy Multiple Selections (`ab_selections`)

```
Activated when:  var.selections is non-empty AND var.plans is empty
Attaches to:     aws_backup_plan.ab_plan
```

`var.selections` accepts either a **list** or a **map**:

```hcl
# List form — each entry must have a "name" attribute
selections = [
  {
    name      = "my-selection"
    resources = ["arn:aws:ec2:..."]
    selection_tags = [...]   # MUST be plural!
  }
]

# Map form — keys become selection names
selections = {
  my_selection = {
    resources     = ["arn:aws:ec2:..."]
    selection_tags = [...]
  }
}
```

### Pathway 3: Multi-Plan Selections (`plan_selections`)

```
Activated when:  var.plans has entries with non-empty "selections" maps
Attaches to:     aws_backup_plan.ab_plans[plan_key]
```

Selections are defined **inside** each plan:

```hcl
plans = {
  my_plan = {
    name  = "my-plan"
    rules = [...]
    selections = {
      my_selection = {
        resources     = ["arn:aws:ec2:..."]
        selection_tags = [...]
      }
    }
  }
}
```

### `var.backup_selections` — NOT a Selection Pathway

**This is the most common source of confusion.** `var.backup_selections` does
**NOT** create any `aws_backup_selection` resource. It is used only for:

1. **AWS Organizations backup policy** JSON content (when `enable_org_policy = true`)
2. **VSS validation** — its `.resources` field is checked for EC2 ARN patterns

If you set `var.backup_selections` without also defining `selections` inside
your plan (or using the legacy selection variables), your backup plan will
have rules but **nothing will be backed up**.

---

## Tag + Condition Interaction

When a selection has both `selection_tags` AND `conditions`, AWS Backup
evaluates them with **AND** semantics:

```
Resource is selected IF:
  (matches ALL selection_tags) AND (matches ALL conditions)
```

### Example

```hcl
selections = [{
  name = "prod-databases"
  resources = ["*"]
  selection_tags = [
    { type = "STRINGEQUALS", key = "Environment", value = "prod" },
    { type = "STRINGEQUALS", key = "BackupRequired", value = "true" }
  ]
  conditions = {
    string_equals = {
      "aws:ResourceTag/ResourceType" = "Database"
    }
    string_not_equals = {
      "aws:ResourceTag/ExcludeFromBackup" = "true"
    }
  }
}]
```

A resource is selected only if it:
- Has tag `Environment = prod` AND
- Has tag `BackupRequired = true` AND
- Has tag `ResourceType = Database` AND
- Does NOT have tag `ExcludeFromBackup = true`

### Key Differences

| Feature | `selection_tags` | `conditions` |
|---------|-----------------|--------------|
| Syntax | List of `{type, key, value}` | Map with `string_equals`, `string_not_equals`, `string_like`, `string_not_like` |
| Key format | Raw tag key (e.g., `"Environment"`) | AWS condition key (e.g., `"aws:ResourceTag/Environment"` or `"aws:tag/Environment"`) |
| Negative matching | Not supported | `string_not_equals`, `string_not_like` |
| Wildcard matching | Not supported | `string_like` (glob patterns) |

---

## Exclusion Logic

Exclusions work through two mechanisms:

### 1. `not_resources` — ARN-level Exclusion

```hcl
resources     = ["arn:aws:ec2:us-east-1:123456789012:instance/*"]
not_resources = ["arn:aws:ec2:us-east-1:123456789012:instance/i-exclude-this"]
```

The selection includes all EC2 instances in the account **except** `i-exclude-this`.

### 2. Negative Conditions — Tag-level Exclusion

```hcl
conditions = {
  string_not_equals = {
    "aws:ResourceTag/Environment" = "dev"
  }
  string_not_like = {
    "aws:ResourceTag/Name" = "test-*"
  }
}
```

Excludes any resource tagged with `Environment = dev` or `Name` starting with `test-`.

### Evaluation Order

```
1. Start with resources matched by `resources` (ARN patterns)
2. Remove resources matched by `not_resources`
3. From the remainder, keep only those matching ALL `conditions`
4. From the remainder, keep only those matching ALL `selection_tags`
```

---

## Cross-Region Copy

Cross-region copy is configured through `copy_actions` inside a rule:

```hcl
rules = [{
  name     = "daily-with-copy"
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
```

### Key Behaviors

1. **Destination vault must exist first** — create it before the plan references it
2. **Independent lifecycles** — the copy's `cold_storage_after` and `delete_after`
   are separate from the source rule's lifecycle. Cold storage transitions happen
   independently in each region
3. **Cost doubling** — both source and copy independently transition to cold storage,
   potentially doubling cold storage costs
4. **No automatic vault lock** — the destination vault needs its own lock configuration

---

## Common Pitfalls

### 1. `selection_tag` vs `selection_tags` (Silent Failure)

The key MUST be `selection_tags` (plural, a list). Using `selection_tag`
(singular) is **silently ignored** because `var.selections` is typed as `any`:

```hcl
# WRONG — tags silently dropped
selections = [{
  name = "my-selection"
  selection_tag = {          # singular!
    type  = "STRINGEQUALS"
    key   = "Environment"
    value = "prod"
  }
}]

# CORRECT — tags applied as expected
selections = [{
  name = "my-selection"
  selection_tags = [         # plural, list of objects
    {
      type  = "STRINGEQUALS"
      key   = "Environment"
      value = "prod"
    }
  ]
}]
```

### 2. `backup_selections` Creates No Selections

`var.backup_selections` does NOT create `aws_backup_selection` resources.
Always define selections inside `plans[*].selections` (multi-plan mode) or
use `var.selection_name` / `var.selections` (legacy mode).

### 3. Empty Selections = Nothing Backed Up

A plan with rules but no selections will be created successfully but will
never trigger any backup jobs. The module now raises a precondition error
when this is detected.

### 4. Duplicate Rules from Dual Pathways

Setting both `var.rule_name` and entries in `var.rules` with the same name
creates duplicate backup jobs. The module now raises a precondition error.

### 5. `rule_name` vs `name` in Plan Rules

Inside `plans[*].rules`, the rule name field is `name` (not `rule_name`).
The `plans` type requires `name = string`; using `rule_name` causes a
Terraform type error.

### 6. Wildcard Resources + Tag Filters Interaction

When `resources = ["*"]` is combined with tag filters, the actual selection
is: "all resources in the account that match the tag filters." This is
intentional and commonly used for tag-driven backup strategies.

### 7. Cross-Region Copy Without Destination Vault Lock

For DR compliance, both the source and destination vaults should have vault
lock configured. The `cross_region_backup` example creates only the source
vault lock — add lock configuration for the destination vault separately.
