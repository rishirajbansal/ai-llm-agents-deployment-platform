################################################################################
# Phase 6: Cost engineering
#
#   per-request cost lines ... gateway/cost_logger.py (LiteLLM callback): tokens, model + guardrail cost, tenant
#   cost dashboard ........... metric filters on the gateway log group + CloudWatch dashboard per tenant / model
#   budget early warning ..... alarm when a tenant's day costs more than 1/30 of its monthly budget (tenants.yaml)
#   benchmark ................ make cost-benchmark: same questions on small / large Bedrock and vLLM, then
#                              evals/benchmark/cost_model.py prices them at 10k / 100k / 1M requests a month
################################################################################

locals {
  tenants_config = yamldecode(file("${local.repo_root}/gateway/tenants/tenants.yaml"))
  # Monthly budgets only: a tenant with another budget_duration gets no alarm (its window doesn't match "per day = 1/30").
  tenant_monthly_budgets = {
    for t in local.tenants_config.tenants : t.id => t.max_budget
    if try(t.max_budget, null) != null && try(t.budget_duration, local.tenants_config.defaults.budget_duration, "30d") == "30d"
  }
}

module "cost_dashboard" {
  source = "../modules/cost-dashboard"

  name                       = "llm-cost-${var.environment}"
  log_group_name             = module.gateway.log_group_name
  tenant_monthly_budgets_usd = local.tenant_monthly_budgets
  alarm_topic_arn            = var.cost_alarm_topic_arn
}
