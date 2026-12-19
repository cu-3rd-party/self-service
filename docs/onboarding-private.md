# Свой проект из приватного репозитория: пошагово

Инструкция для человека, у которого есть личный аккаунт на `git.cu3rd.ru` и приватный
репозиторий с приложением. Всё, что нужно от SRE, — один апрув и один мёрж. Дальше каждый
push в `master` выкатывается сам.

Отличие от публичного репозитория ровно одно: кластер не может тянуть приватный образ
анонимно, поэтому в объявление проекта добавляется запечатанный pull-секрет (шаг 4).

## 1. Приложение

В репозитории должны быть `Dockerfile` и HTTP-сервер, который:

- слушает порт ≥ 1024 (по умолчанию 8080);
- отвечает `200` на `/healthz` — по нему идут пробы;
- работает от non-root (UID 10001) и не пишет в файловую систему;
- собирается под `linux/amd64`.

Тег образа — всегда `git.cu3rd.ru/<твой-логин>/<репозиторий>:<sha коммита>`. Никаких `latest`.

## 2. Токен для реестра

`Settings → Applications → Generate token`, scopes: `write:package` (для push) и
`read:package` (для pull-секрета). Скопировать значение — второй раз оно не покажется.

`Settings → Actions → Secrets → Add secret`: имя `REGISTRY_TOKEN`, значение — токен.

Встроенный `github.token` для registry **не работает**: `docker push` получает `401`.
`docker login`, кстати, при этом проходит — падает именно загрузка слоёв.

## 3. Workflow деплоя

`.forgejo/workflows/deploy.yml` — копия `examples/personal-deploy.yml`. Суть: собрать,
запушить, дернуть действие `cu3rd/self-service/actions/deploy@master`.

```yaml
on:
  push:
    branches: [master]

jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with: {persist-credentials: false}
      - run: |
          echo "${{ secrets.REGISTRY_TOKEN }}" | docker login git.cu3rd.ru -u ${{ github.actor }} --password-stdin
          IMAGE=git.cu3rd.ru/${{ github.repository }}:${{ github.sha }}
          docker build -t "$IMAGE" .
          docker push "$IMAGE"
      - uses: cu3rd/self-service/actions/deploy@master
        with:
          enable-openid-connect: true
          repo: ${{ github.repository }}
          tag: ${{ github.sha }}
          secrets-json: '{}'
          variables-json: '{}'
```

Если у приложения есть свои секреты, они объявляются в проекте (шаг 4) и передаются здесь:
`secrets-json: '{"API_KEY":"API_KEY"}'`, где справа — имя Actions Secret.

Токена платформы нигде нет: действие получает OIDC-токен Forgejo, его проверяет
`self-service-service`, а PR с новым тегом открывает бот `self-service-delivery`.

## 4. Объявление проекта (единственный PR, который ты делаешь руками)

1. Форк `cu3rd/self-service`.
2. В форке файл `projects/<имя>.yaml` (имя — латиницей, оно станет частью namespace):

```yaml
name: myapp              # namespace cu3rd-myapp-prod, релиз myapp-prod-web
team: my-login           # свободная метка владельца
envs:
  prod:                  # ещё можно dev/stage — по одному namespace на env
    apps:
      web:
        repo: my-login/myapp            # твой приватный репозиторий
        image: git.cu3rd.ru/my-login/myapp   # namespace = твой логин, иначе отказ
        tag: <sha первого коммита>
        port: 8080
        ingress:
          - domain: myapp.cu3rd.ru
            targetPort: 8080
        variables:
          APP_ENV: APP_ENV          # справа — имя Actions Variable/Secret
        values:
          sealedPullSecret: <строка из шага ниже>   # обязательно для приватного образа
```

3. Pull-секрет. Нужен `kubeseal` и публичный сертификат из репозитория
   (`certs/sealed-secrets.pem`). Токен — из шага 2 (`read:package`):

```bash
AUTH=$(printf '%s:%s' my-login <ТОКЕН> | base64 -w0)
printf '{"auths":{"git.cu3rd.ru":{"auth":"%s"}}}' "$AUTH" > /tmp/pull.json

kubeseal --cert certs/sealed-secrets.pem --raw \
  --namespace cu3rd-myapp-prod \
  --name myapp-prod-web-pull \
  --scope strict < /tmp/pull.json
```

`--namespace` — `cu3rd-<проект>-<env>`, `--name` — `<проект>-<env>-<app>-pull`. Ошибка в них
даёт `ImagePullBackOff` при полностью «правильном» остальном. Готовую строку вставить в
`values.sealedPullSecret` и удалить `/tmp/pull.json`.

Нет `kubeseal`/не хочется возиться — попроси SRE запечатать: пришли логин и токен
отдельным сообщением (не в PR), SRE вернёт строку.

4. Открыть PR из форка в `cu3rd/self-service` с одним этим файлом.

## 5. Что делает SRE

- жмёт Approve на запуск CI (PR из форка Forgejo не запускает workflow сам — это защита
  раннера, не твоя ошибка) и мёржит;
- всё. Реконсилер создаст namespace, Deployment, Service, Ingress и DNS в течение пары минут.

Дальше правки `projects/*.yaml` тебе не нужны: тег, значения объявленных переменных и
секретов меняются доставкой автоматически.

## 6. Дальше — каждый push

`git push` в `master` → сборка → `POST /api/deliver` → бот открывает PR с новым тегом →
проверка, что изменился только тег → merge → apply → rollout. Коммит получает статус
`deploy/prod`; шаг действия ждёт его и падает, если под не поднялся, — зелёная галочка
означает, что приложение реально работает.

Смотреть: `https://myapp.cu3rd.ru/healthz`, историю в PR бота, `kubectl -n cu3rd-myapp-prod get pods`.

Откат: `git revert` сломанного коммита (это обычный push, выкатится сам) либо правка `tag:`
в своём `projects/myapp.yaml` через PR.

## Что почти наверняка сломается

- `Missing or empty Actions value: REGISTRY_TOKEN` — секрет объявлен в проекте, но не создан
  в Actions репозитория. Создать, повторить прогон.
- `401` на `docker push` — используется `github.token` вместо `REGISTRY_TOKEN`.
- `Configuration rejected: image namespace must match repo owner` — `image` указывает не на
  свой логин.
- `Configuration rejected: repo must belong to ...` — этот файл ещё на старом валидаторе;
  писать SRE, обновить бинарь на nxs.
- `need_approval` / workflow не стартует на PR — норма для PR из форка.
- `ImagePullBackOff`, `401` при pull — нет `sealedPullSecret` или в нём чужой namespace/имя.
- Под `CrashLoopBackOff`, а пробы не отвечают — сервер слушает `0.0.0.0`, а не `127.0.0.1`,
  и порт совпадает с `port`/`targetPort` в объявлении.
- Домен занят: DNS `*.cu3rd.ru` уже указывает на кластер, конфликт видно по TLS/404.
