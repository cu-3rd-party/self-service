locals {
  projects = { for f in fileset(path.module, "projects/*.yaml") : trimsuffix(basename(f), ".yaml") => yamldecode(file("${path.module}/${f}")) }
  environments = merge({}, [for name, p in local.projects : {
    for env, config in p.envs : "${name}-${env}" => merge(config, { project = name, env = env })
  }]...)
}
module "project" {
  source         = "./modules/project"
  for_each       = local.environments
  name           = each.key
  config         = each.value
  root           = path.module
  chart_revision = var.chart_revision
  ssh_gateway    = { namespace = var.ssh_gateway_namespace, public_key = var.ssh_gateway_public_key, key_secret = "upstream-key" }
  extra_egress   = try(each.value.extraEgress, [])
  extra_ingress  = try(each.value.extraIngress, [])
}
module "postgres" {
  source    = "./modules/postgres"
  for_each  = { for k, e in local.environments : k => e if try(e.postgres.enabled, false) }
  name      = each.key
  namespace = module.project[each.key].namespace
  # зона нужна, чтобы выбрать хост чтения: ro-local есть только в зонах с репликой
  zone   = try(each.value.zone, "nxs")
  config = each.value.postgres
}
module "redis" {
  source    = "./modules/redis"
  for_each  = { for k, e in local.environments : k => e if try(e.redis.enabled, false) }
  name      = each.key
  namespace = module.project[each.key].namespace
  config    = each.value.redis
}
module "s3" {
  source    = "./modules/s3"
  for_each  = { for k, e in local.environments : k => e if try(e.s3.enabled, false) }
  name      = each.key
  namespace = module.project[each.key].namespace
  config    = each.value.s3
}
locals {
  cold_storage_environments = { for k, e in local.environments : k => e.coldStorage if try(e.coldStorage.enabled, false) }
}
resource "terraform_data" "cold_storage_configuration" {
  input = sort(keys(local.cold_storage_environments))
  lifecycle {
    precondition {
      condition     = length(local.cold_storage_environments) == 0 || var.cold_storage_master != ""
      error_message = "coldStorage requires TF_VAR_cold_storage_master in /etc/cu3rd-self-service/runtime.env on nxs."
    }
  }
}
module "cold_storage" {
  source    = "./modules/cold_storage"
  for_each  = local.cold_storage_environments
  name      = each.key
  namespace = module.project[each.key].namespace
  # per-env override: клиент и шлюз на одном узле не должны ходить через публичный домен
  url        = lookup(var.cold_storage_url_overrides, each.key, var.cold_storage_url)
  master     = var.cold_storage_master
  config     = each.value
  depends_on = [terraform_data.cold_storage_configuration]
}
# The LiteLLM admin key is already in the cluster (delivered with ai-gateway), so nothing is configured on nxs.
# Ключ читаем ВСЕГДА, даже когда ни у одного проекта нет блока ai: — иначе
# провайдер остаётся без ключа, и удаление последнего litellm_key падает с
# 401 «No api key passed in»: убрать ИИ становится невозможно.
data "kubernetes_secret_v1" "litellm" {
  metadata {
    namespace = split("/", var.litellm_key_secret)[0]
    name      = split("/", var.litellm_key_secret)[1]
  }
}
locals {
  litellm_master_key = try(data.kubernetes_secret_v1.litellm.data["LITELLM_MASTER_KEY"], "")
}
module "ai" {
  source    = "./modules/ai"
  for_each  = { for k, e in local.environments : k => e if try(e.ai.enabled, false) }
  name      = each.key
  namespace = module.project[each.key].namespace
  project   = each.value.project
  env       = each.value.env
  base_url  = "${var.litellm_url}/v1"
  config    = each.value.ai
}
locals {
  smtp_environments = { for k, e in local.environments : k => e.smtp if try(e.smtp.enabled, false) }
}
resource "terraform_data" "smtp_configuration" {
  input = sort(keys(local.smtp_environments))
  lifecycle {
    precondition {
      condition     = length(local.smtp_environments) == 0 || var.smtp_password != ""
      error_message = "smtp requires TF_VAR_smtp_password in /etc/cu3rd-self-service/runtime.env on nxs."
    }
  }
}
module "smtp" {
  source     = "./modules/smtp"
  for_each   = local.smtp_environments
  name       = each.key
  namespace  = module.project[each.key].namespace
  mailbox    = { host = var.smtp_host, port = var.smtp_port, user = var.smtp_user, password = var.smtp_password }
  config     = each.value
  depends_on = [terraform_data.smtp_configuration]
}
