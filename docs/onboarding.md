# Подключить своё приложение из личного аккаунта

Один PR в `cu3rd/self-service`, один апрув SRE, один merge — и дальше каждый push
в ваш репозиторий выкатывается сам. Править валидатор, выдавать токены и заводить
секреты платформы не нужно.

## Что нужно от вас

1. Репозиторий на `git.cu3rd.ru` в **личном аккаунте** (или в своей организации).
   Репозиторий **публичный**: так образ в registry доступен кластеру без pull-секрета.
2. `Dockerfile` в корне. Процесс работает от непривилегированного пользователя,
   слушает порт **≥ 1024** (по умолчанию платформа ждёт 8080), есть HTTP-роут
   для проб (например `/healthz`).
3. Actions в репозитории включены (по умолчанию включены).

## Шаг 1. Проект: PR в cu3rd/self-service

Скопируйте `examples/personal-service.yaml` в `projects/<имя>.yaml` (имя = имя файла,
латиницей, строчными) и поправьте три поля:

```yaml
name: myapp
team: alice                                    # ваш логин Forgejo (или название команды)
envs:
  prod:
    apps:
      web:
        repo: alice/myapp                      # ваш репозиторий
        image: git.cu3rd.ru/alice/myapp        # namespace = владелец репозитория
        tag: initial
        ingress:
          - {domain: myapp.cu3rd.ru, targetPort: 8080}
```

Что можно не писать: `zone` (по умолчанию `nxs`), `quota` (2 CPU / 4Gi / 5Gi),
`resources`, `probes`, `port` (выводится из `targetPort`). Ресурсы и квоту SRE
уточнит на ревью, если приложению нужно больше.

Если приложение читает настройки из окружения — перечислите их явно:

```yaml
        variables:                       # env в контейнере: имя Actions Variable
          APP_NAME: APP_NAME
        secrets:                         # env в контейнере: имя Actions Secret
          TELEGRAM_BOT_TOKEN: TELEGRAM_BOT_TOKEN
```

Доставляются **только** перечисленные имена. Секреты шифруются публичным
сертификатом платформы, в git попадает шифротекст. Каждое имя справа должно
существовать как Actions Secret в вашем репозитории: если его нет, доставка
падает с `Missing or empty Actions value: <ИМЯ>`.

Откройте PR (можно из форка). Это единственное, что нужно от SRE: ревью и merge.
PR из форка Forgejo не запускает CI сам — SRE подтверждает запуск (кнопка Approve
в Actions) и мёржит; оба действия в одном ревью.

## Шаг 2. CI: сборка образа + доставка

Положите в свой репозиторий `.forgejo/workflows/deploy.yml` из
`examples/personal-deploy.yml`. Нужен один свой секрет — токен реестра:
Settings → Applications → Generate token (scope `write:package`), затем
Settings → Actions → Secrets → `REGISTRY_TOKEN`. `github.token` для `docker push`
не подходит: у него нет права писать пакеты, registry отвечает 401.

Ключевое в workflow:

```yaml
jobs:
  deploy:
    runs-on: homelab-docker
    enable-openid-connect: true        # подтверждает, что доставку собрал ваш репозиторий
    steps:
      - uses: actions/checkout@v4
      - run: |
          image="git.cu3rd.ru/$(printf '%s' "$GITHUB_REPOSITORY" | tr '[:upper:]' '[:lower:]')"
          echo "$REGISTRY_TOKEN" | docker login git.cu3rd.ru -u "$GITHUB_ACTOR" --password-stdin
          docker build -t "$image:$GITHUB_SHA" .
          docker push "$image:$GITHUB_SHA"
      - uses: https://git.cu3rd.ru/cu3rd/self-service/actions/deploy@master
        with:
          tag: ${{ github.sha }}
          secrets-json: ${{ toJSON(secrets) }}
          variables-json: ${{ toJSON(vars) }}
```

Своих секретов для доставки не нужно: action сам находит проект по `repo:`,
шифрует объявленные значения и отправляет доставку в self-service-service с
OIDC-токеном. Номер проекта/окружения/приложения указывать необязательно
(для монорепо с несколькими приложениями — `project`, `environment`, `app`).

## Что происходит после merge проекта

1. Платформа создаёт namespace, квоту, NetworkPolicy, при необходимости Postgres/S3,
   DNS-запись и Ingress — всё из вашего `projects/<имя>.yaml`.
2. Первый прогон CI открывает первую доставку. Она сливается автоматически, как и
   последующие: сервис проверяет подпись OIDC-токена, что доставка собрана в вашем
   репозитории из основной ветки, что изменились только тег и значения **объявленных**
   переменных, и что файл проходит валидатор платформы.
3. Процесс на nxs применяет master (до минуты), Argo CD обновляет под, зелёная
   галочка CI означает «под реально поднялся»: action ждёт commit status
   `deploy/<env>`, который платформа ставит после `kubectl rollout status`.

`git.cu3rd.ru/alice/myapp` нужен публичным: если репозиторий приватный, добавьте в
`values` проекта `sealedPullSecret` (см. README, раздел про приватные образы) — без
него под не сможет скачать образ.

## Границы, которые не обсуждаются ревью

- `repo` и `image` — ваш аккаунт (`alice/...` → `git.cu3rd.ru/alice/...`). Чужой
  namespace или чужой репозиторий валидатор отклонит.
- Сменить тег и значения объявленных переменных — можно автоматически. Добавить новую
  переменную, домен, ресурсы — только PR-ом в `projects/<имя>.yaml` и ревью SRE.
- Домены — только в зоне `cu3rd.ru`. Wildcard-домены не поддерживаются.
- Проект нельзя назвать с цифры; имя проекта = имя файла.

## Если что-то не работает

- `Delivery rejected: No OIDC token` — в джобе нет `enable-openid-connect: true`.
- `Delivery rejected: Workflow repository must match the application repo` — доставляете
  из репозитория, которого нет в `repo:` проекта.
- `No application in projects/*.yaml declares repo …` — проект ещё не смёржен в master.
- `Delivery needs review` в комментарии PR — сервис оставил доставку SRE: смотрите
  причину в комментарии (обычно это правка кроме тега/env, черновик PR или метка
  `no-automerge`).
- Логи платформы: `journalctl -u cu3rd-self-service-watch -n 100` на nxs — там решения
  наблюдателя («master moved …; applying», «applied <sha> in Ns»); раздача статусов
  rollout — `journalctl -u 'cu3rd-self-service-status-*' -n 50`. Ошибки самого apply —
  `journalctl -u cu3rd-self-service.service -n 100` (ручной прогон) или в выводе
  наблюдателя за то же время. Применённая ревизия — `cat /var/lib/cu3rd-self-service/applied-revision`.
- Доставка применилась, а галочка `deploy/<env>` в CI не зелёная — смотрите
  `journalctl -u 'cu3rd-self-service-status-*'`: статус ставится после того, как поды
  действительно стали Ready, и повторяется раз в минуту.
