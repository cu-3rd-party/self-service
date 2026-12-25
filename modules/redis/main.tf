# Управляемый Redis внутри namespace проекта: одна реплика, без персистентности.
# Нужен для pub/sub и кэша: сообщения и так теряются при рестарте, а данные
# приложение обязано уметь восстановить (у нас — из Postgres).
terraform {
  required_providers {
    random     = { source = "hashicorp/random" }
    kubernetes = { source = "hashicorp/kubernetes" }
  }
}

variable "name" { type = string }
variable "namespace" { type = string }
variable "config" {
  type = object({
    enabled   = bool
    targetEnv = optional(string, "REDIS_URL")
  })
}

locals {
  host = "${var.name}-redis.${var.namespace}.svc.cluster.local"
  # redis://:<password>@host:6379/0 — формат, который понимают redis-py, ioredis,
  # go-redis и redis-cli.
  url = "redis://:${random_password.redis.result}@${local.host}:6379/0"
}

resource "random_password" "redis" {
  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "redis" {
  metadata {
    name      = "${var.name}-redis"
    namespace = var.namespace
  }
  data = { (var.config.targetEnv) = local.url }
}

# Отдельный секрет для самого пода: пароль нужен redis-server как переменная
# окружения, а приложению через envFrom — только URL.
resource "kubernetes_secret_v1" "auth" {
  metadata {
    name      = "${var.name}-redis-auth"
    namespace = var.namespace
  }
  data = { password = random_password.redis.result }
}

resource "kubernetes_deployment_v1" "redis" {
  metadata {
    name      = "${var.name}-redis"
    namespace = var.namespace
    labels = {
      "app.kubernetes.io/name" = "${var.name}-redis"
    }
  }
  spec {
    # Ровно один под: два Redis без репликации — это split brain, часть
    # подписчиков теряла бы сообщения. Recreate, чтобы поды не пересекались.
    replicas = 1
    strategy { type = "Recreate" }
    selector {
      match_labels = { "app.kubernetes.io/name" = "${var.name}-redis" }
    }
    template {
      metadata {
        labels = { "app.kubernetes.io/name" = "${var.name}-redis" }
      }
      spec {
        automount_service_account_token = false
        enable_service_links            = false
        security_context {
          run_as_non_root = true
          run_as_user     = 999
          run_as_group    = 999
          fs_group        = 999
          seccomp_profile { type = "RuntimeDefault" }
        }
        container {
          name              = "redis"
          image             = "redis:7.4-alpine"
          image_pull_policy = "IfNotPresent"
          # Пароль не попадает в pod spec: подставляется шеллом из окружения.
          command = ["sh", "-c"]
          args = [
            "exec redis-server --save '' --appendonly no --maxmemory 64mb --maxmemory-policy allkeys-lru --requirepass \"$REDIS_PASSWORD\"",
          ]
          env {
            name = "REDIS_PASSWORD"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.auth.metadata[0].name
                key  = "password"
              }
            }
          }
          port {
            name           = "redis"
            container_port = 6379
          }
          security_context {
            allow_privilege_escalation = false
            read_only_root_filesystem  = true
            capabilities { drop = ["ALL"] }
            # Провайдер выставляет опущенные булевы поля как false, и PodSecurity
            # "restricted" отвергал под с runAsNonRoot=false — задаём явно.
            # В образе redis: UID 999, GID 1000.
            run_as_non_root = true
            run_as_user     = 999
            run_as_group    = 1000
            seccomp_profile { type = "RuntimeDefault" }
          }
          resources {
            requests = { cpu = "20m", memory = "32Mi" }
            limits   = { cpu = "200m", memory = "96Mi" }
          }
          readiness_probe {
            tcp_socket { port = "redis" }
            period_seconds    = 5
            timeout_seconds   = 2
            failure_threshold = 3
          }
          liveness_probe {
            tcp_socket { port = "redis" }
            period_seconds    = 20
            timeout_seconds   = 2
            failure_threshold = 3
          }
          volume_mount {
            name       = "data"
            mount_path = "/data"
          }
        }
        volume {
          name = "data"
          empty_dir {}
        }
      }
    }
  }
}

resource "kubernetes_service_v1" "redis" {
  metadata {
    name      = "${var.name}-redis"
    namespace = var.namespace
    labels = {
      "app.kubernetes.io/name" = "${var.name}-redis"
    }
  }
  spec {
    selector = { "app.kubernetes.io/name" = "${var.name}-redis" }
    port {
      name        = "redis"
      port        = 6379
      target_port = "redis"
    }
  }
}
