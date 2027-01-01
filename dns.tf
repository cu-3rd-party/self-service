locals {
  # Записи заводятся только в зоне cu3rd.ru (единственная, на которую у платформы есть
  # токен). Имена под внешними зонами (config.ExtraZones валидатора — ysapunova.ru)
  # обслуживаются вручную: Cloudflare отверг бы чужое имя, и apply падал бы целиком.
  ingress_domains = flatten([for env in values(local.environments) : [
    for app in values(try(env.apps, {})) : [
      for domain in concat([for route in try(app.ingress, []) : route.domain], try(app.host, "") != "" ? [app.host] : []) : {
        domain = domain
        zone   = try(env.zone, "nxs")
      } if can(regex("(^|\\.)cu3rd\\.ru$", domain))
    ]
  ]])
  # Multiple paths/apps may share a domain within an environment; one A record.
  domain_zones = { for route in local.ingress_domains : route.domain => route.zone... }
  # Точечные исключения: домены, вход которых идёт через чужой Traefik, хотя
  # приложение живёт на другом узле. Остальные домены зоны продолжают ходить на
  # её собственный адрес (home — на WAN домашнего узла, порты проброшены).
  ingress_address_overrides = {
    "vibe.cu3rd.ru" = "nxs"
  }
  zone_addresses = {
    # 85.192.48.255 (основной адрес nxs) недоступен из РФ с 2026-11-07, 2.26.191.8 — второй адрес nxs
    nxs = "2.26.191.8"
    grm = "87.120.126.156"
    # xgrm: своего Traefik нет — вход через Traefik grm
    xgrm = "87.120.126.156"
    # home: Traefik на домашнем узле опубликован пробросом портов на WAN-адрес
    # (проверено: https://94.29.34.190/ отвечает 404 за ~40 мс, HTTP-01 для ACME
    # на :80 проходит). Отдельного адреса nxs больше не нужно: домашний Traefik
    # отдаёт домены зоны home напрямую и не зависит от доступности nxs.
    home = "94.29.34.190"
    altu = "95.165.87.112"
  }
}
# Вход SSH-шлюза (homelab ssh-gateway/, hostPort 8222 на grm): ssh -p 8222 <логин>@ssh.cu3rd.ru
resource "cloudflare_dns_record" "ssh_gateway" {
  count   = var.cloudflare_zone_id != "" ? 1 : 0
  zone_id = var.cloudflare_zone_id
  name    = "ssh.cu3rd.ru"
  type    = "A"
  content = local.zone_addresses["grm"]
  ttl     = 120
  proxied = false
  comment = "Managed by cu3rd/self-service; SSH gateway (sshpiper) on grm:8222"
}
resource "terraform_data" "dns_configuration" {
  input = sort(keys(local.domain_zones))
  lifecycle {
    precondition {
      condition     = length(local.domain_zones) == 0 || var.cloudflare_zone_id != ""
      error_message = "Ingress requires TF_VAR_cloudflare_zone_id and CLOUDFLARE_API_TOKEN in /etc/cu3rd-self-service/cloudflare.env on nxs."
    }
  }
}
resource "cloudflare_dns_record" "app" {
  for_each   = var.cloudflare_zone_id != "" ? local.domain_zones : {}
  zone_id    = var.cloudflare_zone_id
  name       = each.key
  type       = "A"
  content    = local.zone_addresses[lookup(local.ingress_address_overrides, each.key, each.value[0])]
  ttl        = 120
  proxied    = false
  comment    = "Managed by cu3rd/self-service; TLS terminates at Traefik"
  depends_on = [terraform_data.dns_configuration]
}
# Запись создана вручную до перевода бота в self-service. После первого apply блок можно убрать.
# Прежние бекенды расширения на xmsk; записи созданы вручную, теперь их
# обслуживает lmsapi (grm). После первого apply блоки можно убрать.
import {
  to = cloudflare_dns_record.app["lms.exams.cu3rd.ru"]
  id = "${var.cloudflare_zone_id}/331a8ead440eb8ef80f19aef94845169"
}
import {
  to = cloudflare_dns_record.app["lms.swap.cu3rd.ru"]
  id = "${var.cloudflare_zone_id}/be69767b4d6406a8ad78cddb138ba245"
}
import {
  to = cloudflare_dns_record.app["lms.workshop.cu3rd.ru"]
  id = "${var.cloudflare_zone_id}/f05a1408810edcad20ba77aa9c5910ab"
}
import {
  to = cloudflare_dns_record.app["api.lms.cu3rd.ru"]
  id = "${var.cloudflare_zone_id}/f969527232d33e742a3f8c686ddbceb5"
}
import {
  to = cloudflare_dns_record.app["feedback.cu3rd.ru"]
  id = "${var.cloudflare_zone_id}/140fd7c6508ca103db26be20edb4ad90"
}

import {
  to = cloudflare_dns_record.app["bot.root-day.cu3rd.ru"]
  id = "${var.cloudflare_zone_id}/db6fc979e33d5a299af598262b7480d1"
}
# Запись lib.cu3rd.ru создана вручную для прежнего прода 3rd-library (тот же адрес nxs).
# После первого apply блок можно убрать.
import {
  to = cloudflare_dns_record.app["lib.cu3rd.ru"]
  id = "${var.cloudflare_zone_id}/c5f8f78b851341db01c885ea451116f9"
}
# Запись root-day.cu3rd.ru создана вручную для сайта в homelab (тот же адрес grm).
# После первого apply блок можно убрать.
import {
  to = cloudflare_dns_record.app["root-day.cu3rd.ru"]
  id = "${var.cloudflare_zone_id}/95a9067ea6b74694333c857b2a92d63c"
}
# Запись culc-bot.cu3rd.ru создана вручную для прежнего деплоя lit-club (Jedi_kitten)
# в docker compose на xgrm. После первого apply блок можно убрать.
import {
  to = cloudflare_dns_record.app["culc-bot.cu3rd.ru"]
  id = "${var.cloudflare_zone_id}/0625914ec227010a91ffb6d904f9f8b5"
}
# Запись cinema.cu3rd.ru создана вручную для прежнего деплоя cinema-club (Jedi_kitten)
# в docker compose на xgrm. После первого apply блок можно убрать.
import {
  to = cloudflare_dns_record.app["cinema.cu3rd.ru"]
  id = "${var.cloudflare_zone_id}/11930049b034bf980307c7ed7af67a21"
}
# Apex cu3rd.ru был создан вручную как proxied-редирект на app.pdfbrain.ai; теперь это
# главный сайт платформы (home-page на grm) — запись забираем под управление self-service.
import {
  to = cloudflare_dns_record.app["cu3rd.ru"]
  id = "${var.cloudflare_zone_id}/09432bb4dd029420563ae9a91875bf2b"
}
# Записи musicclub.cu3rd.ru и dev.musicclub.cu3rd.ru созданы вручную для прежнего
# GitOps-деплоя musicclub (тот же адрес grm). После первого apply блоки можно убрать.
import {
  to = cloudflare_dns_record.app["musicclub.cu3rd.ru"]
  id = "${var.cloudflare_zone_id}/5c30b659b81e1318c10387fba9cdc2a3"
}
import {
  to = cloudflare_dns_record.app["dev.musicclub.cu3rd.ru"]
  id = "${var.cloudflare_zone_id}/46c8eaca35dcd64e151ac12f4d793ac4"
}
