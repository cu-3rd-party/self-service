# Эксплуатация

`ops/reconcile.sh`, `ops/status.sh` и `ops/watch.sh` устанавливаются отдельно в
`/opt/cu3rd-self-service/`. Доставку ведёт долгоживущий `cu3rd-self-service-watch.service`:
он опрашивает `origin/master` дешёвым `git ls-remote` раз в 5 с и применяет новую ревизию
сразу, без ожидания таймера. После каждого прогона наблюдатель перепроверяет master и,
если ревизия успела уехать за время apply, запускает ещё один прогон без паузы — так
очередь merge'ей схлопывается в один дополнительный круг, а не по кругу на каждый тик.
Раз в час выполняется полный ре-примен на дрейф. Раздача rollout-статусов вынесена в
`status.sh`: он вызывается после apply (транзиентным юнитом) и раз в минуту наблюдателем,
поэтому ожидание подов никогда не задерживает следующую ревизию. Все apply — из
наблюдателя и ручные — сериализуются одним lock-файлом `/var/lib/cu3rd-self-service/reconcile.lock`.
Чарт привязан к SHA применяемого commit.
Сам процесс не обновляет свою установленную копию: изменения ops проходят отдельно.

На nxs:

```sh
systemctl status cu3rd-self-service-watch.service
journalctl -u cu3rd-self-service-watch -n 100 --no-pager    # решения наблюдателя и тайминги
journalctl -u 'cu3rd-self-service-status-*' -n 50 --no-pager # раздача rollout-статусов
systemctl start cu3rd-self-service.service                  # разовый apply (oneshot, вручную)
FORCE_APPLY=1 /opt/cu3rd-self-service/reconcile.sh          # полный ре-примен на дрейф
cat /var/lib/cu3rd-self-service/applied-revision
kubectl -n argocd get applications | grep cu3rd
```

- `/etc/cu3rd-self-service/runtime.env`: root-only пароли и ключ шифрования.
- `/etc/cu3rd-self-service/backend.hcl`: S3 backend, native lockfile, versioned bucket.
- `/root/k8s/keys/cu3rd-self-service-runtime.env`: резервная копия ключа на том же хосте.
- `/opt/cu3rd-self-service/repo`: checkout; `.terraform/` содержит метаданные backend,
  поэтому весь каталог закрыт от посторонних пользователей.
- `/var/lib/cu3rd-self-service`: статус и зашифрованный временный план.

Ключ шифрования необходимо отдельно сохранить вне nxs. Версионирование state защищает
от перезаписи, но не заменяет независимую резервную копию RustFS и ключа. Без ключа
восстановить state невозможно. После ротации postgres/S3 admin обновите runtime.env.

Админский ключ LiteLLM apply читает из Kubernetes Secret
`cu3rd-ai-gateway-prod/ai-gateway-prod-litellm-env` (доставляется вместе с `ai-gateway`),
вручную на nxs ничего прописывать не нужно. Пока ни одно окружение не заказало `ai`, Secret
не читается. Если LiteLLM недоступен, plan не обновит ключи и весь apply остановится до
восстановления `ai-gateway` (так же, как при недоступном RustFS для `s3`).

Ключ `ai` (`litellm_key`) создаётся с значением, которое генерирует сам apply (`random_password`):
провайдер LiteLLM не возвращает ключ после создания (write-only, нужен OpenTofu 1.11+). Чтобы
перевыпустить ключ, увеличьте `key_generation` в `modules/ai/main.tf`: после merge Secret получит
новое значение, поды нужно перезапустить.

Бэкенд использует отдельного S3-пользователя, ограниченного state bucket. Доступ к
RustFS admin и Postgres superuser нужен только процессу apply. Postgres подключается
к ClusterIP сервиса `pg-grm-rw`, TLS require; клиентские URL направлены в pooler.

В PR выполняются schema/semantic checks (валидатор self-service-validator) и helm lint. Привилегированный tofu plan
не запускается на коде PR. Полный план доступен в журнале apply после merge; plaintext
JSON плана передаётся проверке через pipe и не сохраняется. Sensitive значения скрыты
провайдерами, state и saved plans обязательно шифруются AES-GCM/PBKDF2.

## Токен доставки

Приложению токен платформы не выдаётся. CI приложения отправляет доставку в
[self-service-service](https://git.cu3rd.ru/cu3rd/self-service-service) с OIDC-токеном
Forgejo (`enable-openid-connect: true`), привязанным к содержимому доставки и репозиторию
приложения. Ветку и PR создаёт бот доставки `self-service-delivery` своим токеном
`DELIVERY_TOKEN`; токен живёт только в секрете кластера (запечатан в
`deployments/self-service-service/prod/worker.yaml`), в репозитории приложения его нет.

Токен бота: пользователь `self-service-delivery`, права `write:repository` + `write:issue`,
write-доступ только к `cu3rd/self-service`, не входит в sre/merge whitelist. Ротация —
новый токен через `/root/k8s/self-service-delivery-token.sh add <service>`, запечатать
заново и обновить Actions Secret `DELIVERY_TOKEN` репозитория сервиса.

Проверка `SOURCE_REPOSITORY` предотвращает ошибки настройки; она не является криптографическим
доказательством происхождения PR: токен можно использовать вне workflow. Поэтому PR, которые
меняют только тег или значения переменных, сливает self-service-service лишь с OIDC-токеном
Forgejo, привязанным к содержимому доставки и репозитории приложения. Все остальные PR
проверяет SRE: любые другие изменения, доставки без подтверждения и доставки самого сервиса.
Метка `no-automerge` на PR оставляет его на ревью.

Отключить автомёрдж: убрать `self-service-approver` из списков апрува и merge защиты `master`.

## Восстановление/откат

Остановить `cu3rd-self-service-watch.service`, сохранить текущие state и ключ, вернуть конфигурацию отдельным revert PR.
Не подменять state старой версией без проверки реальных ресурсов. Не удалять lockfile,
пока не установлено отсутствие работающего apply. Удаления и замены выполняются автоматически из проверенного master.

## Cloudflare DNS и ingress

В `/etc/cu3rd-self-service/cloudflare.env` (root, chmod 600):

```sh
CLOUDFLARE_API_TOKEN='<token>'
TF_VAR_cloudflare_zone_id='<zone-id-cu3rd.ru>'
```

Токен: Zone → DNS → Edit, ограниченный cu3rd.ru. Zone → Zone → Read нужен только
для автоматического обнаружения Zone ID, если он ещё неизвестен. Привилегированные
ключи не записываются в Git, Variables или Secrets приложений. После изменения
установить актуальные `ops/*.sh` в `/opt/cu3rd-self-service/` и юнит
`ops/cu3rd-self-service-watch.service` в `/etc/systemd/system/`, выполнить
`systemctl daemon-reload` и `systemctl restart cu3rd-self-service-watch.service`;
таймер `cu3rd-self-service.timer` при установке отключается
(`systemctl disable --now cu3rd-self-service.timer`), чтобы не было второго пути.
Если ревизия не менялась с прошлого apply, снимите отметку
`/var/lib/cu3rd-self-service/applied-revision` (или запустите наблюдатель с
`FORCE_APPLY=1`), иначе ждать придётся часового ре-примена.

DNS создаётся OpenTofu, маршруты — Argo CD, сертификаты — cert-manager. Выпуск
сертификата ждёт распространения DNS и доступности HTTP-01 на внешнем порту 80.
Проверка: `kubectl -n <namespace> get ingress,certificate,challenge`.
Новые ingress без настроенной Cloudflare зоны останавливают plan до apply.
Наличие записи в Cloudflare проверяется обычным plan/create; существующие записи
импортируются вручную после проверки владельца, без allow-overwrite.

## TLS вне ingress (hysteria)

hysteria слушает UDP на публичном IP узла, Traefik его не терминирует, поэтому
ingress-аннотация `cert-manager.io/cluster-issuer` такой сертификат не выпустит.
Вместо неё приложение объявляет ресурс `Certificate` ключом `values.certificates`
(шаблон `charts/app/templates/certificate.yaml`), а поды получают секрет через
`values.extraVolumes`/`extraVolumeMounts`.

Как это устроено в проекте `vpn`:

- `certificates.hy-cu3rd` в приложении `node` выпускает `hy.cu3rd.ru` через
  ClusterIssuer `letsencrypt` (DNS-01, зона cu3rd.ru в Cloudflare) в секрет
  `hy-cu3rd-tls`. `hy.cu3rd.ru` указывает на Traefik кластера — для DNS-01 это
  не важно, а клиенты ходят на IP узла, присылая SNI `hy.cu3rd.ru`, и видят
  ровно этот сертификат.
- Секрет монтируется каталогом (без subPath) в `/etc/hy-tls` каждого узла-агента
  (`node`, `node-nxs`, `node-xgrm`). Пути `/etc/hy-tls/tls.crt` и
  `/etc/hy-tls/tls.key` прописаны в конфигурации endpoint'а
  (`tls_cert_file`/`tls_key_file`), оттуда их берёт движок.
- Сертификат объявлен ровно в одном приложении проекта: три `Certificate` на
  один `secretName` перезаписывали бы друг друга. Остальные узлы только
  монтируют готовый секрет.

Ротация. cert-manager переписывает секрет сам (за 30 дней до истечения),
kubelet обновляет файлы в поде без перезапуска. Движок читает пару только на
старте, поэтому узел-агент включает mtime файла в хеш конфигурации endpoint'а:
новый файл — это новый конфиг, движок перезапускается штатно (SIGTERM, простой
секунды, клиенты переподключаются) в пределах одного опроса панели (15 с).
Ничего делать руками не нужно.

Диагностика:

```sh
kubectl -n cu3rd-vpn-prod get certificate,order,challenge
kubectl -n cu3rd-vpn-prod get secret hy-cu3rd-tls -o jsonpath='{.data.tls\.crt}' \
  | base64 -d | openssl x509 -noout -subject -issuer -dates -ext subjectAltName
kubectl -n cu3rd-vpn-prod logs deploy/vpn-prod-node --tail=50   # «движок запущен», ошибки сертификата
```

Если endpoint в панели в состоянии `error` с путём `/etc/hy-tls/tls.crt`, значит
секрет не смонтирован или пара не читается: проверь `extraVolumes` в
`projects/vpn.yaml` и что `Certificate` готов (`READY=True`).

## Декларативное удаление

`check-plan.py` печатает количества create/update/delete/replacement, но не запрещает
удаление. БД, роли, бакеты, пользователи и namespaces не имеют `prevent_destroy`.
S3 bucket/user используют `force_destroy`; Argo Applications — foreground finalizer,
PVC не имеют keep/Delete=false. Ресурсы вне self-service state и его Argo Applications
не затрагиваются. После обновления ops установите скрипт отдельно в /opt, как обычно.

`cleanup-tls.py` запускается после apply и при часовой дрейф-ревизии (наблюдатель не
дёргает apply на каждый тик, пока master не менялся), даже при неизменном
master. В namespaces self-service он удаляет только cert-manager TLS Secrets, у которых
уже нет Certificate и ссылок из Ingress. Это необходимо, потому что общий cert-manager
не включает certificate-owner-ref. Namespace deletion самостоятельно удаляет все Secrets.

Для сценария двух PR сначала убедитесь, что первая ревизия появилась в
`/var/lib/cu3rd-self-service/applied-revision` и ресурсы действительно удалены, затем
возвращайте YAML. Наблюдатель обрабатывает актуальный master и не воспроизводит каждый
промежуточный commit. Продолжают действовать блокировка state и review SRE.

## Владельцы и исключения для merge

CODEOWNERS, официальный review и merge защищённого master назначены `cu3rd/sre`.
У команды доступ admin только к self-service, не ко всем репозиториям организации.
Сейчас единственный участник — pxc1984. Обычный merge требует CI и один аппрув SRE.
`apply_to_admins=false` позволяет SRE-администраторам репозитория явно выбрать force merge
без ревью; этот механизм Forgejo обходит также другие проверки защиты ветки. Перед ним
проверяйте CI. Merge whitelist ограничен SRE: членство только в Owners не даёт права
обычного или force merge через PR. Системные администраторы сохраняют возможность
менять настройки экземпляра и репозитория.

## SSH-шлюз

`ssh -p 8222 <login>@ssh.cu3rd.ru` → sshpiper в namespace `ssh-gateway` на grm (homelab
`ssh-gateway/`, hostPort 8222, порт открыт в `hosts/firewall.toml`). На каждое приложение
с блоком `ssh` tofu создаёт там `Pipe` с именем логина; запись `ssh.cu3rd.ru` — `dns.tf`.

- Диагностика: `kubectl -n ssh-gateway get pipes`, `kubectl -n ssh-gateway logs deploy/sshpiper`.
  `Permission denied` до входа в контейнер — ключа человека нет в `authorizedKeys` или
  неверный логин; ошибка после — sshd приложения не принял ключ шлюза или не запущен.
- Ключи шлюза — SealedSecret'ы `host-key` и `upstream-key`, исходники в `/root/k8s/keys/ssh-gateway-*`
  на nxs. При замене `upstream-key` обновите `ssh_gateway_public_key` в `variables.tf`: чарт
  разложит новый ключ по приложениям без перезапуска подов.
- CRD `pipes.sshpiper.com` ставит homelab; без него `tofu plan` падает на `kubernetes_manifest`.
