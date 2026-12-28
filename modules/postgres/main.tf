terraform {
  required_providers {
    postgresql = { source = "cyrilgdn/postgresql" }
    random     = { source = "hashicorp/random" }
    kubernetes = { source = "hashicorp/kubernetes" }
  }
}
variable "name" { type = string }
variable "namespace" { type = string }
variable "config" {
  type = object({
    enabled        = bool
    targetEnv      = optional(string, "DATABASE_URL")
    format         = optional(string, "url")
    pooler         = optional(bool, true)
    simpleProtocol = optional(bool, false)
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
  data       = { (var.config.targetEnv) = var.config.format == "npgsql" ? local.npgsql : local.url }
  depends_on = [postgresql_grant.public]
}
