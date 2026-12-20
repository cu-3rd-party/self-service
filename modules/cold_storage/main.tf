terraform {
  required_providers {
    kubernetes = {
      source = "hashicorp/kubernetes"
    }
  }
}
variable "name" { type = string }
variable "namespace" { type = string }
variable "url" { type = string }
variable "master" {
  type      = string
  sensitive = true
}
variable "config" {
  type = object({
    enabled         = bool
    targetEnvPrefix = optional(string, "COLD_")
  })
}
locals {
  # Each environment gets its own bucket and a derived key scoped to it.
  # The secret derivation is mirrored in s3tg (src/s3/auth.rs).
  bucket     = var.name
  access_key = "ss-${local.bucket}"
  secret_key = sha256("s3tg-cold-v1:${local.access_key}:${var.master}")
}
resource "kubernetes_secret_v1" "cold" {
  metadata {
    name      = "${var.name}-cold"
    namespace = var.namespace
  }
  data = {
    "${var.config.targetEnvPrefix}ACCESS_KEY"  = local.access_key
    "${var.config.targetEnvPrefix}SECRET_KEY"  = local.secret_key
    "${var.config.targetEnvPrefix}URL"         = var.url
    "${var.config.targetEnvPrefix}BUCKET_NAME" = local.bucket
    "${var.config.targetEnvPrefix}REGION"      = "us-east-1"
  }
}
