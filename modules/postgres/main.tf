terraform {
  required_providers {
    postgresql = { source = "cyrilgdn/postgresql" }
    random     = { source = "hashicorp/random" }
    kubernetes = { source = "hashicorp/kubernetes" }
  }
}
variable "name" { type = string }
variable "namespace" { type = string }
# Зона окружения: от неё зависит, есть ли рядом с подом реплика pg-grm (см. replica_zones).
variable "zone" {
  type    = string
  default = "nxs"
}
variable "config" {
  type = object({
    enabled        = bool
    targetEnv      = optional(string, "DATABASE_URL")
    format         = optional(string, "url")
    pooler         = optional(bool, true)
    simpleProtocol = optional(bool, false)
    # read — второй DSN тем же пользователем и паролем, но на хост чтения:
    # приложение держит два пула (write → primary, read → ближайшая реплика).
    read = optional(object({
      enabled   = optional(bool, false)
      targetEnv = optional(string, "DATABASE_READ_URL")
      # Явный хост (например pg-grm-ro, если локальной реплики заведомо нет).
      # По умолчанию выбирается по зоне: ro-local в зонах с репликой, иначе pg-grm-ro.
      host = optional(string)
      # По умолчанию — тот же формат, что у основного DSN.
      format = optional(string)
      # PgBouncer есть только перед primary (pg-grm-pooler-rw); для реплик пулера нет.
      pooler = optional(bool, false)
    }), {})
    # hosts — одна переменная со всеми хостами через запятую: "rw,ro-local,ro".
    # Приложение само решает, что с ней делать: libpq/Npgsql Host=a,b,c, свой пул
    # по списку или health-check. Read-your-writes остаётся на приложении.
    hosts = optional(object({
      enabled   = optional(bool, false)
      targetEnv = optional(string, "DATABASE_HOSTS")
    }), {})
  })
}
locals {
  database = replace(var.name, "-", "_")
  # Direct connection is for clients that need session features (e.g. Prisma migrations).
  host = var.config.pooler ? "pg-grm-pooler-rw.postgres.svc.cluster.local" : "pg-grm-rw.postgres.svc.cluster.local"
  # PgBouncer в transaction-режиме не умеет prepared statements: клиент получает
  # 08P01 «bind message supplies N parameters». pgx понимает этот параметр и
  # переключается на простой протокол; на DSN других проектов он не влияет,
  # пока проект не попросил явно.
  query  = var.config.simpleProtocol ? "?default_query_exec_mode=simple_protocol" : ""
  url    = "postgresql://${local.database}:${random_password.db.result}@${local.host}:5432/${local.database}${local.query}"
  npgsql = "Host=${local.host};Port=5432;Database=${local.database};Username=${local.database};Password=${random_password.db.result};No Reset On Close=true"
}
locals {
  # pg-grm-ro-local — Service с internalTrafficPolicy: Local (homelab
  # postgres/service-ro-local.yaml): отдаёт поду только реплику на его же узле,
  # ~0,1 мс на запрос вместо ~37 мс до primary на другом узле.
  ro_local = "pg-grm-ro-local.postgres.svc.cluster.local"
  # pg-grm-ro — любая реплика, запрос едет по сети; нужна там, где локальной нет.
  ro = "pg-grm-ro.postgres.svc.cluster.local"
  # Узлы, где реально живут реплики pg-grm: nxs (pg-grm-2) и home (pg-grm-3).
  # На grm — primary, на xgrm/altu инстансов pg-grm нет вовсе, и у ro-local там
  # НЕТ эндпоинтов: соединение не отвергается, а висит до TCP-таймаута (~130 с,
  # замерено). Поэтому хост чтения по умолчанию выбирается по зоне окружения,
  # а не всегда ro-local. Реплику перенесли на другой узел — поправьте список.
  replica_zones = ["nxs", "home"]
  read_format   = coalesce(var.config.read.format, var.config.format)
  read_host = coalesce(
    var.config.read.host,
    contains(local.replica_zones, var.zone) ? local.ro_local : local.ro,
  )
  read_url    = "postgresql://${local.database}:${random_password.db.result}@${local.read_host}:5432/${local.database}${local.query}"
  read_npgsql = "Host=${local.read_host};Port=5432;Database=${local.database};Username=${local.database};Password=${random_password.db.result};No Reset On Close=true"
  # Порт у всех хостов один (5432), поэтому в строке его нет: так она годится
  # и для libpq (host=a,b,c), и для Npgsql (Host=a,b,c). Порядок: primary
  # (запись) → ближайшая реплика → любая реплика.
  hosts = join(",", ["pg-grm-rw.postgres.svc.cluster.local", local.ro_local, local.ro])
  # Ключи одного Secret: приложение получает их через envFrom, отдельный
  # секрет/пароль не нужен. Без read/hosts в YAML набор ключей прежний.
  secret = merge(
    { (var.config.targetEnv) = var.config.format == "npgsql" ? local.npgsql : local.url },
    var.config.read.enabled ? { (var.config.read.targetEnv) = local.read_format == "npgsql" ? local.read_npgsql : local.read_url } : {},
    var.config.hosts.enabled ? { (var.config.hosts.targetEnv) = local.hosts } : {},
  )
}
resource "random_password" "db" {
  length  = 48
  special = false
}
resource "postgresql_role" "app" {
  name                = local.database
  login               = true
  password            = random_password.db.result
  superuser           = false
  create_database     = false
  create_role         = false
  replication         = false
  skip_reassign_owned = true
}
resource "postgresql_database" "app" {
  name  = local.database
  owner = postgresql_role.app.name
}
resource "postgresql_grant" "public" {
  database    = postgresql_database.app.name
  role        = "public"
  object_type = "database"
  privileges  = []
}
# pg-grm-backup (pg_dumpall as role backup) fails on any database it cannot connect to.
resource "postgresql_grant" "backup" {
  database    = postgresql_database.app.name
  role        = "backup"
  object_type = "database"
  privileges  = ["CONNECT"]
}
resource "kubernetes_secret_v1" "db" {
  metadata {
    name      = "${var.name}-db"
    namespace = var.namespace
  }
  # Ключи read/hosts живут в том же Secret и с тем же паролем; добавление ключа
  # меняет только сам Secret, поэтому после включения read/hosts нужен rollout пода:
  # envFrom читается при старте контейнера.
  data       = local.secret
  depends_on = [postgresql_grant.public]
}
