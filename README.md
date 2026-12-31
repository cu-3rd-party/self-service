# cu3rd self-service

Приложения и ресурсы cu3rd описываются в `projects/*.yaml`. Основная ветка — **master**.
OpenTofu создаёт namespace, квоты, NetworkPolicy, Postgres, S3 и Argo CD Application.
Argo CD разворачивает приложения из общего чарта. Инфраструктура homelab остаётся отдельно.

Источником может быть **любой аккаунт или организация этого Forgejo**:
`repo: <owner>/<имя>` и `image: git.cu3rd.ru/<owner>/<имя>` (namespace образа
совпадает с владельцем репозитория; зеркала `cu3rd`/`cu3rd-private` доступны
проектам организаций платформы). Подключение нового источника не требует правки
валидатора: он выводит правила из имени репозитория. `team` — свободная метка
владельца. Пошагово — `docs/onboarding.md`.

## Завести приложение

1. Скопируйте `examples/personal-service.yaml` в `projects/<имя>.yaml`, укажите свой
   аккаунт, репозиторий и домен. Откройте PR из форка: это единственный шаг, который
   требует ревью SRE (ревью и merge).
2. В репозитории приложения положите `.forgejo/workflows/deploy.yml` из
   `examples/personal-deploy.yml`: сборка образа под своим аккаунтом (`docker login`
   с личным токеном `REGISTRY_TOKEN`, scope `write:package`) и шаг
   `cu3rd/self-service/actions/deploy@master` с `enable-openid-connect: true`.
   Токена платформы у приложения нет: доставку подтверждает OIDC.
3. Значения, которые приложение читает из окружения, объявите в проекте
   (`variables:` / `secrets:` — слева имя env, справа имя Actions Variable/Secret).
   Доставляются только перечисленные имена; секреты уходят в git шифротекстом.
4. После merge проекта первый же прогон CI открывает первую доставку, и она
   сливается автоматически: сервис проверяет OIDC-подпись происхождения и то, что
   PR меняет только тег и значения объявленных переменных. Правки сверх этого
   (новый домен, ресурсы, переменные) — PR в `projects/<имя>.yaml` и ревью SRE.
5. Зелёная галочка CI означает «реально развернулось на кластере»: после merge delivery
   процесс на nxs дожидается `kubectl rollout status` (новые поды Ready) и ставит
   commit status `deploy/<env>` на коммит приложения. Финальный шаг
   `cu3rd/self-service/actions/deploy` ждёт именно этот статус (до 25 минут).
   Если PR ещё не смёржен или rollout не завершился — джоба заканчивается ошибкой.

```yaml
name: telegram-bot
team: bot-devs
envs:
  dev:
    zone: nxs
    postgres:
      enabled: true
      targetEnv: DB_CONNSTRING
      format: url
    s3:
      enabled: true
      targetEnvPrefix: S3__
      quotaBytes: 2147483648
    apps:
      bot:
        repo: cu3rd/my-bot
        image: git.cu3rd.ru/cu3rd/my-bot
        tag: initial
        port: null
        secrets:
          TELEGRAM_BOT_TOKEN: TELEGRAM_BOT_TOKEN
        variables:
          TELEGRAM_BOT_NAME: TELEGRAM_BOT_NAME
```

Слева — имя env внутри контейнера, справа — имя Actions Secret/Variable. Имена справа
пишутся uppercase. Можно переименовывать, например `Bot__Token: TELEGRAM_BOT_TOKEN`.
Передаются только перечисленные значения. Необъявленные ключи CI не копируются в приложение.
При отсутствии/пустом значении workflow завершается ошибкой, сохраняя предыдущий деплой.
Многострочные значения поддерживаются. Пока нет первой доставки, приложения с mappings
не запускаются; заказанные ресурсы могут быть созданы заранее.

Секреты шифруются публичным сертификатом `certs/sealed-secrets.pem` в strict scope:
namespace `cu3rd-<проект>-<env>`, Secret `<проект>-<env>-<app>-env`.
Открытые токены не записываются в Git, аргументы команд или логи. JSON контекста secrets
обрабатывается доверенным delivery-скриптом в памяти; используйте проверенную версию action.
Изменение доставки меняет аннотацию pod template, вызывая rollout. Чтобы заменить токен
или переменную, обновите Actions Settings и повторно запустите delivery. Изменение настроек
Forgejo само по себе не запускает workflow.

## Публикация HTTP-приложения

В каждом окружении у приложения задайте список `ingress`:

```yaml
envs:
  dev:
    zone: nxs
    apps:
      backend:
        repo: cu3rd/my-app
        image: git.cu3rd.ru/cu3rd/my-app
        tag: initial
        ingress:
          - domain: testcontainer.dev.cu3rd.ru
            targetPort: 8080
  prod:
    zone: grm
    apps:
      backend:
        repo: cu3rd/my-app
        image: git.cu3rd.ru/cu3rd/my-app
        tag: initial
        ingress:
          - domain: testcontainer.cu3rd.ru
            targetPort: 8080
```

После merge в master платформа создаёт:

1. Cloudflare A-запись: `nxs` → `2.26.191.8`, `grm` → `87.120.126.156`,
   `xgrm` → `87.120.126.156`.
   Режим DNS only (`proxied: false`), TTL 120 секунд. Один домен — одна DNS-запись,
   даже если несколько приложений делят его по путям.
2. Service с портом **80**, направленным на `targetPort` контейнера (1024–65535).
3. Ingress класса Traefik, сертификат Let's Encrypt через cert-manager HTTP-01,
   перенаправление HTTP → HTTPS. Внешние порты: **80 и 443**, HTTPS завершается на Traefik;
   от Traefik до приложения идёт HTTP. Cloudflare не терминирует TLS.

`port` можно не указывать: основной порт выводится из первого `targetPort`.
Для нескольких доменов/портов добавьте элементы списка. Необязательный `paths: [/api]`
ограничивает маршрут; по умолчанию `[/]`. Один домен может делиться между приложениями
в одном окружении по разным путям. Дубли домен/путь и использование одного домена
разными проектами или окружениями отклоняются. Wildcard-домены не поддерживаются.

Старый синтаксис `host`/`paths`/`port` поддерживается, но нельзя смешивать его с
`ingress` у одного приложения. Для существующих DNS-записей требуется проверка и
`tofu import`; платформа не перехватывает их автоматически.

Полный пример: `examples/ingress.yaml`. Ключ Cloudflare хранится только на nxs;
его не нужно передавать репозиториям приложений. Для смены IP узлов платформа
обновляет `zone_addresses` в `dns.tf`. Удаление маршрута удаляет его DNS-запись, Ingress, маршрутный Service и сертификат.
Служебные TLS Secrets очищаются после удаления сертификата.

## SSH-доступ в контейнер

Блок `ssh` у приложения открывает вход в его контейнер через общий шлюз платформы:

```sh
ssh -p 8222 <login>@ssh.cu3rd.ru
```

```yaml
    apps:
      box:
        repo: cu3rd/alpine-vm
        image: git.cu3rd.ru/cu3rd/alpine-vm
        tag: <тег>
        ssh:
          login: alpine-vm          # необязательно; по умолчанию <проект>-<env>-<app>
          user: vm                  # пользователь внутри контейнера (не root)
          port: 2222                # порт sshd в контейнере, по умолчанию 2222
          authorizedKeys:           # кто может войти: публичные ключи людей
            - ssh-ed25519 AAAA... ivan@laptop
```

SSH не передаёт имя хоста, поэтому контейнер выбирается именем пользователя: адрес и порт
у всех одни, `login` уникален на всю платформу. Шлюз (sshpiper, homelab `ssh-gateway/`)
сверяет ключ человека со списком `authorizedKeys` и сам входит в контейнер своим ключом.

- **Дать или забрать доступ** — PR, меняющий `authorizedKeys`. После merge шлюз подхватывает
  список за минуту, под не перезапускается. Уже открытые сессии не рвутся.
- Ключ — одна строка `<тип> <base64> [комментарий]`, без опций; до 50 ключей.
- Пароли и вход в обход шлюза не поддерживаются: порт sshd доступен только шлюзу
  (NetworkPolicy) и соседям по namespace.

Что требуется от образа: sshd, работающий без root (UID 10001, без capabilities) на
`ssh.port`, который пускает `ssh.user` по ключам из файла
`/run/self-service/ssh/authorized_keys` — туда платформа монтирует публичный ключ шлюза.
Минимальный `sshd_config`:

```
Port 2222
HostKey /home/vm/.sshd/ssh_host_ed25519_key
PidFile none
AuthorizedKeysFile /run/self-service/ssh/authorized_keys
StrictModes no
PasswordAuthentication no
```

Готовый образ «виртуальной машины» — [cu3rd/alpine-vm](https://git.cu3rd.ru/cu3rd/alpine-vm)
(`projects/alpine-vm.yaml`); его `sshd_config` и `entrypoint.sh` можно взять за основу.
Блок `ssh` сочетается с `port`/`ingress`: sshd можно добавить и в обычное приложение.

## Виртуальные машины (KubeVirt)

Когда контейнера мало (нужен root, свой kernel, systemd, Docker внутри), окружение может
заказать настоящую ВМ. Она работает в поде KubeVirt, но со своим ядром: root внутри ВМ
не даёт доступа к узлу.

> **Сейчас выключено** (2026-11-14): KubeVirt снят с кластера, проекты с `vms` не проходят проверку.

```yaml
envs:
  prod:
    zone: nxs            # только зоны с аппаратной виртуализацией (сейчас nxs)
    quota: {cpu: 2, memory: 2Gi, storage: 10Gi}
    vms:
      box:
        os: alpine-3.24  # образ системы
        cpu: 1           # целые ядра, 1–4
        memory: 512Mi    # 128Mi–4Gi
        disk: 4Gi        # 1Gi–20Gi, том local-path на узле зоны
        ssh:             # необязательно
          login: alpine-kvm
          user: vm       # не root; root внутри — doas -s
          authorizedKeys: [ssh-ed25519 AAAA... me@laptop]
```

Вход: `ssh -p 8222 <login>@ssh.cu3rd.ru`, как в [SSH-доступе в контейнер](#ssh-доступ-в-контейнер).
Пример — `projects/alpine-vm.yaml`.

- Диск создаётся из образа один раз при создании ВМ (CDI) и переживает перезапуски.
  Удаление ВМ из YAML удаляет и диск.
- В квоту идёт больше, чем `memory`: KubeVirt добавляет ~430Mi накладных расходов на под ВМ
  (512Mi ВМ ≈ 940Mi `limits.memory`). Пока CDI импортирует образ, он создаёт временный
  scratch-том размером с диск: квоте `storage` нужно ≥ 2 × `disk` (+~6%).
- Изменение `cpu`/`memory` применяется при следующем запуске ВМ: выключите её изнутри
  (`doas poweroff`), KubeVirt поднимет её заново уже с новыми параметрами. `reboot` не
  поможет: он перезагружает гостя в том же поде.
- Сеть ВМ подчиняется тем же NetworkPolicy, что и поды проекта.
- Смена зоны окружения с ВМ: диск local-path создастся заново на новом узле (пустой).

## Метрики и логи

Для **всех приложений**, включая воркеры без HTTP, автоматически доступны:
CPU, память, сеть, рестарты, readiness и stdout/stderr. Общий Prometheus собирает
метрики Kubernetes, Alloy на каждом узле отправляет логи в Loki. Агент/sidecar
в приложение не добавляется; права Kubernetes приложению не нужны.

Дашборд: [cu3rd / Self-service](https://grafana.iamamaev.ru/d/cu3rd-self-service).
Фильтры: namespace (`cu3rd-<project>-<env>`), pod и поиск по логам. Срок хранения
задаётся общей платформой: сейчас 30 дней для Prometheus и Loki. Логи из файлов
внутри контейнера не собираются: приложение должно писать в stdout/stderr.

Для бизнес-метрик приложение должно отдавать Prometheus/OpenMetrics endpoint.
Добавьте в **приложение** в любом окружении:

```yaml
metrics:
  enabled: true
  port: 9090       # необязательно: основной port приложения, либо 9090 для воркера
  path: /metrics  # значение по умолчанию
  interval: 30s   # 15s, 30s или 60s
```

Платформа создаёт PodMonitor и открывает только этот порт для Prometheus из
namespace monitoring. Отдельный Service/Ingress или публичный домен для метрик
не нужен. Работает и с `port: null` у ботов/воркеров. `enabled: false` или удаление
`metrics` удаляет PodMonitor и разрешение в сети; базовые метрики и логи остаются.
Если endpoint отсутствует, метрики нельзя получить одной настройкой: добавьте
экспортер в приложение. По умолчанию HTTP scrape выключен, чтобы не создавать 404.

В Loki доступны `namespace`, `pod`, `container`, `app`, `node`, а для новых подов
self-service также `platform="self-service"`, `project`, `environment`, `application`:

```logql
{job="pods", platform="self-service", project="my-project", environment="dev"}
```

В Prometheus у метрик приложения есть те же project/environment/application,
namespace/pod и node. Произвольные идентификаторы запросов и текст логов в labels
не переносятся. Доступ к Grafana пока общий платформенный; выдача прав командам
не меняется этим подключением.

## Автоматически создаваемые переменные

| Опция | Переменные контейнера |
|---|---|
| Postgres `targetEnv: DB_CONNSTRING`, `format: url` | `DB_CONNSTRING=postgresql://…` |
| Postgres `format: npgsql` | `Host=…;Port=5432;Database=…;Username=…;Password=…;No Reset On Close=true` |
| Postgres `simpleProtocol: true` | к url-DSN добавляется `?default_query_exec_mode=simple_protocol` |
| Postgres `read: {enabled: true}` | `DATABASE_READ_URL` — тот же пользователь, хост чтения (ближайшая реплика) |
| Postgres `hosts: {enabled: true}` | `DATABASE_HOSTS` — `pg-grm-rw…,pg-grm-ro-local…,pg-grm-ro…` одной строкой |
| S3 `targetEnvPrefix: S3__` | `S3__ACCESS_KEY`, `S3__SECRET_KEY`, `S3__URL` (`https://storage.cu3rd.ru`), `S3__BUCKET_NAME` |
| AI `targetEnvPrefix: AI__` | `AI__API_KEY`, `AI__BASE_URL` (`https://ai.cu3rd.ru/v1`), `AI__MODEL` при заданном `model` |
| SMTP `targetEnvPrefix: SMTP_` | `SMTP_HOST` (`smtp.yandex.ru`), `SMTP_PORT` (`465`), `SMTP_USER` (`cu3rd.party@yandex.com`), `SMTP_PASSWORD` |
| Redis `targetEnv: REDIS_URL` | `REDIS_URL=redis://:<пароль>@<имя>-redis.<namespace>.svc.cluster.local:6379/0` |

Postgres — существующий кластер `pg-grm` и transaction pooler, независимо от зоны пода.
Запись всегда идёт через primary, а `read`/`hosts` дают адрес ближайшей реплики:
что это меняет, какие цифры и почему read-your-writes остаётся на приложении —
[docs/postgres.md](docs/postgres.md).
S3 — RustFS на https://storage.cu3rd.ru (grm), path-style, region `us-east-1`. Квота S3 задаётся в байтах. Доступы общие
для приложений одного окружения; переменные ресурсов нельзя перекрыть mappings.
Системные пароли лежат в Kubernetes Secrets и зашифрованном OpenTofu state, не в Git
и не в Forgejo Secrets. Из интерфейса Forgejo их посмотреть нельзя.

## Redis (pub/sub и кэш)

`redis.enabled: true` поднимает в namespace окружения один под Redis 7
(`<имя>-redis`, Service на 6379) без персистентности: `--save ''`, AOF off,
`maxmemory 64mb`, `allkeys-lru`. Приложению секрет `<имя>-redis` приходит через
`envFrom` в контейнеры (и в `preStart`-хук), имя переменной задаётся `targetEnv`
(по умолчанию `REDIS_URL`):

```yaml
envs:
  prod:
    redis:
      enabled: true
      targetEnv: REDIS_URL
```

Реплика ровно одна и пересоздаётся через `Recreate`: два Redis без репликации —
это split brain, часть подписчиков теряла бы сообщения. Данные между рестартами
не сохраняются, поэтому в Redis держат только то, что приложение умеет
пересчитать или перечитать из Postgres (сигналы pub/sub, кэш). Пароль лежит в
секрете `<имя>-redis-auth`, в pod spec не попадает. Под занимает 20m/32Mi
(лимит 200m/96Mi) — учитывайте это в `quota`.

## Хуки жизненного цикла

Чарт умеет запускать команду до старта приложения и давать время на остановку:

```yaml
apps:
  api:
    values:
      lifecycle:
        preStart: {command: [sh, -c, "alembic upgrade head"]}
        preStop: {command: [sh, -c, "sleep 5"]}
      terminationGracePeriodSeconds: 45
```

`preStart` — init-контейнер `pre-start` с тем же образом, `env`, секретами и
ресурсами, что у приложения; его падение не даёт поду подняться (упавшая
миграция не пустит приложение на несогласованную схему). Хук выполняется на
каждом поде, поэтому он обязан быть идемпотентным и сериализоваться сам
(advisory lock в миграциях). `preStop` выполняется в контейнере приложения перед
SIGTERM: время дожать in-flight запросы и отдать лидерство. По умолчанию
`terminationGracePeriodSeconds` — кластерные 30 с; для миграций и graceful
shutdown ставьте больше.

## Холодное хранилище (Telegram)

Сервис `s3tg` (S3 API на `https://s3tg.cu3rd.ru`, path-style, region `us-east-1`)
хранит чанки в приватном Telegram-канале, метаданные — в общей базе `pg-grm`.
Окружение заказывает себе доступ:

```yaml
envs:
  prod:
    coldStorage:
      enabled: true
      targetEnvPrefix: COLD_   # по умолчанию COLD_
```

В контейнер попадают `COLD_ACCESS_KEY`, `COLD_SECRET_KEY`, `COLD_URL`,
`COLD_BUCKET_NAME`, `COLD_REGION`. Доступы свои у каждого окружения: ключ
`ss-<проект>-<env>` может работать только со своим бакетом и не видит чужие.
Ключ выводится из мастер-секрета платформы, поэтому в Kubernetes Secret пароль
не хранится, а бакет создаётся при первом обращении. Это холодный архив:
одна копия, нет versioning/lifecycle, запись и чтение идут через Telegram.
Endpoint работает только в path-style, поэтому в клиенте нужен
`addressing_style: path` (для AWS CLI — `--endpoint-url` и
`aws configure set default.s3.addressing_style path`).

Пример:

```python
import boto3
from botocore.config import Config
s3 = boto3.client("s3", endpoint_url=os.environ["COLD_URL"],
                  aws_access_key_id=os.environ["COLD_ACCESS_KEY"],
                  aws_secret_access_key=os.environ["COLD_SECRET_KEY"],
                  region_name=os.environ["COLD_REGION"],
                  config=Config(s3={"addressing_style": "path"}))
s3.put_object(Bucket=os.environ["COLD_BUCKET_NAME"], Key="backup.tar.zst", Body=data)
```

## Доступ к LLM (OpenRouter)

Платформа держит общий аккаунт OpenRouter и прокси LiteLLM на `https://ai.cu3rd.ru`
(проект `ai-gateway`). Окружение заказывает себе ключ:

```yaml
envs:
  dev:
    ai:
      enabled: true
      targetEnvPrefix: AI__            # по умолчанию AI_
      model: openai/gpt-4o-mini        # необязательно: попадёт в AI__MODEL
      models: [openai/gpt-4o-mini]     # необязательно: разрешённые модели; без списка — все
      budgetUsd: 10                    # необязательно: лимит расходов в $
      budgetPeriod: 30d                # период сброса бюджета, по умолчанию 30d
      rpm: 60                          # необязательно: запросов в минуту
      tpm: 100000                      # необязательно: токенов в минуту
```

API OpenAI-совместимый: любой OpenAI SDK с `base_url=$AI__BASE_URL` и
`api_key=$AI__API_KEY`. Модели называются как в OpenRouter (`anthropic/claude-sonnet-4.5`,
`google/gemini-2.5-flash`). Embeddings, изображения и аудио идут через тот же ключ.
Изменение лимитов в YAML обновляет ключ на месте, значение ключа не меняется. Ключ общий
для приложений окружения. Расходы видны в Grafana и в `https://ai.cu3rd.ru/ui`.
Ключи для людей (не сервисов) выдают owner'ы платформы в UI LiteLLM.

Пример вызова из Python и подробности подключения — в [cu3rd/ai-gateway](https://git.cu3rd.ru/cu3rd/ai-gateway).

## Почта (SMTP)

Платформа даёт общий ящик `cu3rd.party@yandex.com` в Яндексе, как у `library`:

```yaml
envs:
  prod:
    smtp:
      enabled: true
      targetEnvPrefix: SMTP_           # по умолчанию SMTP_
```

В контейнер попадают `SMTP_HOST=smtp.yandex.ru`, `SMTP_PORT=465` (неявный TLS, не STARTTLS),
`SMTP_USER` и `SMTP_PASSWORD` (пароль приложения Яндекса). Адрес `From` должен совпадать с
`SMTP_USER`, иначе Яндекс отклонит письмо. Ящик общий для всех проектов: шлите только
служебные письма (коды подтверждения, уведомления), без рассылок — лимит Яндекса порядка
нескольких сотен писем в сутки на весь ящик. Переменные нельзя перекрыть mappings.

Исходящий порт 465 открыт только в зоне `xgrm`: с nxs и grm провайдеры режут SMTP
(проверено 2026-11-14), письма оттуда уйдут в таймаут. Окружение с почтой ставьте в `xgrm`.

## Удаление и пересоздание

Изменения вступают в силу после merge и завершения apply/Argo sync:

| Из YAML убрано | Что удаляется |
|---|---|
| `postgres` или `enabled: false` | База со всеми таблицами, роль, пароль и Secret подключения |
| `s3` или `enabled: false` | Бакет **со всеми объектами/версиями**, пользователь, политика, ключи и Secret |
| `ai` или `enabled: false` | Ключ LiteLLM (сразу перестаёт работать) и Secret; история расходов остаётся в LiteLLM |
| Элемент `ingress` | Его DNS-запись и маршрутизация; сертификат обновляется/удаляется |
| Элемент `values.persistence` | PVC и данные тома (для текущего local-path с reclaimPolicy Delete) |
| Смена `zone` окружения | Тома: данные local-path лежат на диске старого узла, поэтому на новом создаются пустые PVC (имя с суффиксом `-<зона>`), старые удаляются. Нужные данные перенесите заранее |
| ВМ в `vms` | VirtualMachine, её диск со всеми данными, Service и маршрут SSH |
| Приложение в `apps` | Argo Application и его Deployment, Service, Ingress, SealedSecret, PVC и сертификаты |
| Окружение или весь файл проекта | Все его ресурсы, включая namespace и данные |

Можно оставить `apps: {}` или убрать `apps`, сохранив заказанные БД/S3. База и S3
задаются на уровне окружения: удаление одного приложения само по себе их не удаляет.
Снимки в `deployments/` не создают ресурсы: файл удалённого приложения становится
неактивным и не мешает apply; при возвращении приложения используется снова.

Чтобы сбросить базу: PR №1 убирает `postgres`; **дождитесь успешного apply** и только
потом вливайте PR №2, возвращающий секцию. Будут новая пустая база, роль и новый пароль.
Одинаково работает для S3 и томов. Если убрать и вернуть секцию до применения первой
ревизии, итоговая конфигурация не изменилась и сброса не будет. Ресурсы удаляются
асинхронно; проверяйте журнал provisioner и завершение удаления в Kubernetes.

Удаление данных необратимо без независимого бэкапа. Возвращение YAML создаёт пустой
ресурс и не восстанавливает старые данные. Само приложение может заполнить его при
запуске миграциями. После удаления PostgreSQL активные подключения принудительно
закрываются провайдером. Приложения получают актуальные ссылки на Secrets при rollout.

## Ограничения и безопасность

- Новые namespaces имеют префикс `cu3rd-`, restricted Pod Security, отдельные квоты и
  NetworkPolicy. По умолчанию pod работает UID/GID 10001 без service-account token;
  образ должен поддерживать запуск без root. HTTP-порт: 1024–65535.
- Между приложениями разрешён доступ внутри своего namespace. Разрешены DNS, Postgres,
  S3 и внешний HTTP(S); private ranges и IP узлов исключены из internet egress.
- SSH (блок `ssh`): снаружи открыт только шлюз `ssh.cu3rd.ru:8222`; приватный ключ шлюза
  лежит в его namespace и в namespace проектов не попадает. Вошедший получает оболочку с
  правами приложения: видит его переменные и секреты, сеть — как у пода.
- Для каждого окружения создаётся отдельный Argo AppProject с единственным namespace.
- Actions self-service запускаются на `homelab-docker`: сейчас это `cu3rd-nxs` и
  `cu3rd-grm`, без метки `ru`. Раннер `cu3rd-wrk` с меткой `ru` не подходит под
  этот selector. Actions проверяет YAML и тесты без ключей инфраструктуры. Привилегированный apply
  выполняется отдельным systemd-процессом на nxs, а не общим DinD-раннером.
- В первой версии apply использует административный kubeconfig и доступы Postgres/S3
  из root-only файлов на nxs. Любые изменения master — доверенный административный код:
  нужны защита ветки, обязательное ревью SRE и запрет прямого push.
- YAML — источник правды: удаление секции удаляет соответствующие ресурсы **вместе
  с данными**. Удаления и замены разрешены после обычного review/merge в master.
  Никаких дополнительных ручных разрешений на destroy нет.
- Ключи CI не предоставляются PR. Не запускайте delivery из PR/pull_request_target.
- В первой версии `team` документирует владельца; автоматической выдачи Forgejo/RBAC
  прав и входа в Grafana пока нет. Права выдаёт платформа.
- Existing apps из homelab пока не импортированы: миграция отдельным PR с проверкой
  имён, паролей и отключением прежнего контроллера. Импорт нельзя делать вслепую.

Подробности эксплуатации и восстановления: [docs/operations.md](docs/operations.md).
