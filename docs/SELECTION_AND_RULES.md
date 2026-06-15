# 备份选择与规则：合并、覆盖与排除逻辑

> 这份文档回答一个问题：**当 rules 和 selections 叠在一起后，到底哪些资源会被真正纳入备份？**
> 重点放在那些"看起来配上了、实际没生效"的静默陷阱上。
>
> 配套的机械化验证见 `tests/selection_logic.tftest.hcl`（原生 `terraform test`，需 Terraform ≥ 1.7，无需 AWS 凭证）。

---

## TL;DR — 一张决策表

模块有**两套互斥的输入风格**，由 `var.plans` 是否为空决定走哪一套：

| 你设置了… | 走哪条路 | 实际创建的资源 | 其余输入的命运 |
|---|---|---|---|
| `var.plans` **非空** | 多 plan 路径 | `aws_backup_plan.ab_plans` + `aws_backup_selection.plan_selections`（来自 `plans[*].selections`） | `rule_name`/`rule_*`/`rules`/`selection_name`/`selection_*`/`selections` 全部**被静默忽略** |
| `var.plans` 为空 + `rule_name` 或 `rules` | 旧式单 plan 路径 | `aws_backup_plan.ab_plan` | — |
| `var.plans` 为空 + `selection_name` | 旧式单选 | `aws_backup_selection.ab_selection` | 缺 `selection_name` 时**什么都不建** |
| `var.plans` 为空 + `selections` | 旧式多选 | `aws_backup_selection.ab_selections` | — |
| `var.backup_selections`（任何情况） | **不创建 selection** | 仅在 `enable_org_policy=true` 时进 `aws_organizations_policy`；否则只参与 Windows VSS 校验 | 普通备份场景下**完全无效** |

> 一句话：**`var.plans` 是硬开关。** 设了它，就只认 `plans` 里的东西；没设它，才认旧式顶层变量。两套别混用。

---

## 1. `var.plans` 硬开关（最大的静默失效来源）

`main.tf:13`：

```hcl
should_create_legacy_plan = var.enabled && length(var.plans) == 0 && length(local.rules) > 0
```

`selection.tf:2`（旧式单选 `ab_selection`）与 `selection.tf:72`（旧式多选 `ab_selections` 的 `selections_map` 过滤）都带 `length(var.plans) == 0` 的条件。

**后果**：只要 `var.plans` 非空，下列输入即使写了也**不会报错、也不会生效**：

- `rule_name` / `rule_schedule` / `rule_lifecycle_*` / `rules`
- `selection_name` / `selection_resources` / `selection_conditions` / `selection_tags` / `selections`

如果你既写了 `plans = {...}` 又写了顶层 `selection_resources = [...]`，那个 `selection_resources` 是**死的**。要么全用 `plans`，要么全用旧式变量。

---

## 2. 真正创建 `aws_backup_selection` 的只有三条路径

| 资源（源码位置） | 输入变量 | 生效前置条件 |
|---|---|---|
| `aws_backup_selection.ab_selection`（`selection.tf:1`） | `selection_name` + `selection_resources` / `selection_conditions` / `selection_tags` | `selection_name != null` **且** `plans` 为空 **且** 有规则（否则没有 plan 可挂） |
| `aws_backup_selection.ab_selections`（`selection.tf:93`） | `var.selections`（list 需带 `name`，或 map） | `plans` 为空 |
| `aws_backup_selection.plan_selections`（`selection.tf:154`） | `var.plans[*].selections`（map，**键即 selection 名**） | `plans` 非空 |

> 注意 `ab_selection` 的 `plan_id = aws_backup_plan.ab_plan[0].id`（`selection.tf:6`）。所以**旧式单选必须同时有规则**，否则连 plan 都不存在，selection 无处可挂。

---

## 3. `var.backup_selections` 的真实作用域（第二大静默失效）

变量描述写着 "Map of backup selections"，极具误导性。它在整个模块里只出现在两处：

- `organizations.tf:25` —— 组装进 `aws_organizations_policy`，**仅当 `enable_org_policy = true`**。
- `main.tf:64` —— 拼进 `local.selection_resources`，**只为 Windows VSS 的 EC2 校验服务**。

**它不会创建任何 `aws_backup_selection`。** 在普通（非 AWS Organizations）备份里设置 `backup_selections`，等于什么都没配——而且不报错。要创建实际选择，请用第 2 节的三条路径之一。

---

## 4. 规则的合并与重复

`main.tf:54`：

```hcl
rules = concat(local.rule, var.rules)
```

`local.rule` 是由单数 `rule_name`（及 `rule_*` 系列）派生的"0 或 1 条"规则；`var.rules` 是规则列表。两者**直接拼接、不去重**。

- 同时用 `rule_name = "daily"` 和 `rules = [{ name = "daily", ... }]` → 产生**两条同名规则**。AWS 在 `apply` 阶段拒绝（规则名在一个 plan 内必须唯一），`plan` 阶段不报。
- 不同名但调度相同 → 两条都保留 → **重复备份、额外成本**，没有任何警告。

> 经验：单 plan 场景里，要么只用 `rule_name` 这一套，要么只用 `rules` 列表，别叠加。

---

## 5. 排除逻辑

- **资源级排除**：`not_resources`（`selection.tf:9` / `:101` / `:162`）从 `resources` 集合中减去匹配项。
- **标签级排除**：`selection_conditions` 里的 `string_not_equals` / `string_not_like`。
- ⚠️ `selection_tags`（ListOfTags）**没有**排除能力——它只有 StringEquals。需要"排除"就必须用 `conditions` 或 `not_resources`。

---

## 6. 标签 vs 条件（用户最常误判的地方）

模块支持两种基于标签的选择机制，它们用**相反的布尔逻辑**，这是官方明确区分的：

| 特性 | `selection_tags`（ListOfTags） | `selection_conditions`（Conditions） |
|---|---|---|
| 多条之间的逻辑 | **OR**（命中任意一条即选中） | **AND**（必须全部命中） |
| 支持的运算符 | 仅 `STRINGEQUALS` | StringEquals / StringLike / StringNotEquals / StringNotLike |
| 能否排除 | 否 | 能（NotEquals / NotLike） |
| AWS 建议 | 旧式、不推荐 | **推荐** |

两条**必须遵守**的写法：

1. **键前缀必须是 `aws:ResourceTag/<TagKey>`。** 用 `aws:tag/...` 是错的，会静默匹配不到任何资源。
   ```hcl
   selection_conditions = {
     string_equals = {
       "aws:ResourceTag/Environment" = "prod"   # 对
       # "aws:tag/Environment"       = "prod"   # 错：静默失效
     }
   }
   ```
2. **不要把两套混用。** 控制台只生成 `conditions`；旧式路径才发 `listOfTags`。混用会导致资源"莫名其妙没被备份"（这是社区里反复出现的事故）。需要"匹配多标签 + 排除"时，统一用 `conditions` 搭配 `not_resources`。

**最常见误解**：在 `selection_tags` 里列两个标签，以为是"两个都满足才备份"。实际是 **OR**——只要满足其中一个就会被选中。要"两个都满足"，请改用 `selection_conditions`（AND）。

> 实务建议：**优先且只用 `selection_conditions`**，并显式写 `resources = ["*"]` 把候选集圈定为全部支持的资源（这与 AWS 控制台生成的结构一致）。

---

## 7. 跨区域复制（`copy_action`）

`copy_action` 定义在**规则层**（`main.tf:202` 与多 plan 的 `:331`），不在 selection 层：

```hcl
rules = [{
  name = "daily"
  # ...
  copy_actions = [{
    destination_vault_arn = "arn:aws:backup:us-west-2:123456789012:backup-vault:dr-vault"
    lifecycle = { cold_storage_after = 30, delete_after = 365 }
  }]
}]
```

**关键事实**：

- `destination_vault_arn` 指向的目标 vault **必须在目标区域预先存在**。**本模块不创建它。**
- ARN 写错、目标 vault 不存在或在错误区域 → `terraform apply` **照样成功**，但复制会在**备份运行时静默失败**（terraform 看不到）。
- 正确范例见 `examples/cross_region_backup/main.tf:31`：它用第二个 provider 自己 `aws_backup_vault.secondary_vault`，再把它的 ARN 喂给 `copy_actions`。跨区域配置都应照这个模式：**先建目标 vault，再引用其 ARN**。
- `lifecycle.cold_storage_after <= delete_after` 会在 plan 阶段被 `local.lifecycle_validations`（`main.tf:73`）校验。

---

## 8. "看起来配了却没生效" 速查表

| 症状 | 根因 | 修法 |
|---|---|---|
| 设了 `selection_resources`，但没建任何 selection | 没设 `selection_name` → `ab_selection` count=0（`selection.tf:2`） | 补 `selection_name` |
| 设了 `plans` 又设了顶层 `selection_*`/`rules`，后者无效 | `var.plans` 硬开关（第 1 节） | 把选择写进 `plans[*].selections`，规则写进 `plans[*].rules` |
| 设了 `backup_selections`，啥都没备份 | 它不创建 selection（第 3 节） | 改用三条真实路径之一；org 场景才配它并开 `enable_org_policy` |
| 标签选择"匹配不到资源" | 条件键用了 `aws:tag/` 而非 `aws:ResourceTag/` | 改前缀 |
| 以为"多标签都满足才备份"，结果范围过大 | `selection_tags` 是 OR | 改用 `selection_conditions`（AND） |
| 跨区域复制不发生 | 目标 vault 没建/ARN 错；模块不管目标 vault | 先建目标 vault，再引用其 ARN |
| `apply` 报规则名重复 | `rule_name` 与 `rules` 同名拼接（第 4 节） | 二选一，避免同名 |

---

## 9. 怎么自检"哪些资源真被备份"

**a) 用 `terraform plan` 数 selection 实例**

```bash
terraform plan
```

在计划输出里查找 `aws_backup_selection.*`：

- `aws_backup_selection.ab_selection` —— 旧式单选（0 或 1 个）。
- `aws_backup_selection.ab_selections["<name>"]` —— 旧式多选。
- `aws_backup_selection.plan_selections["<plan>-<selection>"]` —— plan 路径选择。

**如果一个都没有出现，就没有任何资源会被备份**，无论你设了多少 `backup_selections`。再逐个核对每个 selection 的 `resources` / `condition` / `selection_tag` 块是否符合预期。

**b) 用原生测试锁定行为**

```bash
terraform test          # 需 Terraform ≥ 1.7
```

`tests/selection_logic.tftest.hcl` 用 mock provider + `command = plan`，无需 AWS 凭证，覆盖本文档第 1/3/4/6/7 节的全部静默陷阱（plans 硬开关、backup_selections 无效、规则不去重、标签+条件并存、跨区域目标 vault 不被管理等）。

---

## 来源

- [BackupSelection - AWS Backup API](https://docs.aws.amazon.com/aws-backup/latest/devguide/API_BackupSelection.html)
- [AWS::Backup::BackupSelection BackupSelectionResourceType - CloudFormation](https://docs.aws.amazon.com/AWSCloudFormation/latest/UserGuide/aws-properties-backup-backupselection-backupselectionresourcetype.html)
- [create-backup-selection - AWS CLI Reference](https://docs.aws.amazon.com/cli/latest/reference/backup/create-backup-selection.html)
- [terraform-provider-aws #22568 — selection_tag (Not Backing Up)](https://github.com/hashicorp/terraform-provider-aws/issues/22568)
