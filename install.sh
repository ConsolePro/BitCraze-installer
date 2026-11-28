#!/usr/bin/env bash
# Public installer. Contains deployment templates only, never application code or credentials.
set +x
set -Eeuo pipefail
umask 077

INSTALL_DIR=${BITCRAZE_DIR:-/opt/bitcraze}
PROJECT=bitcraze
NGINX_CONF=/etc/nginx/conf.d/bitcraze.conf

fail() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }
say() { printf '\n%s\n' "$*"; }
secret() { openssl rand -hex 64; }
dc() { docker --config "$INSTALL_DIR/.docker" compose --project-name "$PROJECT" --project-directory "$INSTALL_DIR" --env-file "$INSTALL_DIR/.env" -f "$INSTALL_DIR/compose.yml" "$@"; }

require_root() {
    [[ $EUID == 0 ]] || fail 'Запустите через sudo bash install.sh или sudo bitcraze.'
    [[ $INSTALL_DIR == /* && $INSTALL_DIR != / && ! -L $INSTALL_DIR ]] || fail 'Недопустимый каталог установки.'
}

ask() {
    local variable=$1 label=$2 default=${3:-} value
    if [[ -n $default ]]; then label+=" [$default]"; fi
    read -r -p "$label: " value < /dev/tty || fail 'Требуется интерактивный терминал.'
    value=${value:-$default}
    [[ -n $value && $value != *$'\r'* && $value != *$'\n'* ]] || fail 'Значение не должно быть пустым.'
    printf -v "$variable" '%s' "$value"
}

ask_secret() {
    local variable=$1 label=$2 value
    read -r -s -p "$label: " value < /dev/tty || fail 'Требуется интерактивный терминал.'
    printf '\n' >&2
    [[ -n $value && $value != *$'\r'* && $value != *$'\n'* ]] || fail 'Секрет не должен быть пустым.'
    printf -v "$variable" '%s' "$value"
}

valid_domain() {
    [[ ${#1} -le 253 && $1 =~ ^[a-z0-9.-]+$ && $1 == *.* && $1 != *..* && $1 != *. ]] || return 1
    [[ ! $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
    local label
    local -a labels
    IFS=. read -ra labels <<< "$1"
    for label in "${labels[@]}"; do
        [[ ${#label} -le 63 && $label =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || return 1
    done
}

valid_version() { [[ $1 =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}$ && $1 != latest ]]; }

# dotenv single quotes preserve $, # and spaces. Never source this file as shell code.
env_set() {
    printf '%s' "$2" | python3 -c '
import os, pathlib, re, sys
path, key, value = pathlib.Path(sys.argv[1]), sys.argv[2], sys.stdin.read()
if not re.fullmatch(r"[A-Z][A-Z0-9_]*", key) or any(c in value for c in "\r\n\0"):
    raise SystemExit("Invalid environment entry")
quote = chr(39)
encoded = quote + value.replace("\\", "\\\\").replace(quote, "\\" + quote) + quote
lines = path.read_text().splitlines() if path.exists() else []
lines = [line for line in lines if not line.startswith(key + "=")]
pending = path.with_suffix(".pending")
pending.write_text("\n".join(lines + [key + "=" + encoded]) + "\n")
pending.chmod(0o600)
os.replace(pending, path)
' "${ENV_FILE:-$INSTALL_DIR/.env}" "$1"
}

env_get() {
    python3 - "$INSTALL_DIR/.env" "$1" <<'PY'
import ast, pathlib, sys
for line in pathlib.Path(sys.argv[1]).read_text().splitlines():
    if line.startswith(sys.argv[2] + '='):
        value = line.split('=', 1)[1].strip()
        print(ast.literal_eval(value) if value.startswith(("'", '"')) else value)
        break
PY
}

write_templates() {
    cat > "$INSTALL_DIR/compose.yml" <<'YAML'
x-logging: &logging
  driver: json-file
  options: {max-size: "10m", max-file: "5"}
x-app: &app
  image: ${BOT_IMAGE:?Set BOT_IMAGE}
  env_file: .env
  restart: unless-stopped
  init: true
  read_only: true
  tmpfs: ["/tmp:rw,noexec,nosuid,size=64m"]
  cap_drop: [ALL]
  security_opt: [no-new-privileges:true]
  pids_limit: 256
  stop_grace_period: 30s
  logging: *logging
  depends_on:
    bitcraze-db: {condition: service_healthy}
    bitcraze-redis: {condition: service_healthy}
  networks: [service]
services:
  bitcraze-shop:
    <<: *app
    ports: ["127.0.0.1:8080:8080"]
    healthcheck:
      test: [CMD, python, -c, "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8080/readyz', timeout=4)"]
      interval: 5s
      timeout: 5s
      start_period: 60s
      retries: 24
  support-bot:
    <<: *app
    command: [python, -m, support_bot.main]
    ports: ["127.0.0.1:8082:8082"]
    healthcheck:
      test: [CMD, python, -c, "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8082/readyz', timeout=4)"]
      interval: 5s
      timeout: 5s
      start_period: 60s
      retries: 24
  admin:
    image: ${ADMIN_IMAGE:?Set ADMIN_IMAGE}
    restart: unless-stopped
    read_only: true
    tmpfs: ["/tmp:rw,noexec,nosuid,size=64m"]
    cap_drop: [ALL]
    security_opt: [no-new-privileges:true]
    pids_limit: 128
    logging: *logging
    ports: ["127.0.0.1:8083:8080"]
    depends_on:
      bitcraze-shop: {condition: service_healthy}
    networks:
      service: {ipv4_address: 172.30.74.10}
  bitcraze-db:
    image: ${POSTGRES_IMAGE:-postgres:17}
    environment:
      POSTGRES_USER: postgres
      POSTGRES_DB: ${POSTGRES_DB:?Set POSTGRES_DB}
      POSTGRES_PASSWORD_FILE: /run/secrets/postgres_admin
      APP_POSTGRES_USER: ${POSTGRES_USER:?Set POSTGRES_USER}
      APP_POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?Set POSTGRES_PASSWORD}
    secrets: [postgres_admin]
    volumes:
      - db-data:/var/lib/postgresql/data
      - ./postgres-init.sh:/docker-entrypoint-initdb.d/10-app-role.sh:ro
    restart: unless-stopped
    logging: *logging
    networks: [service]
    healthcheck:
      test: [CMD-SHELL, 'pg_isready -U "$$POSTGRES_USER" -d "$$POSTGRES_DB"']
      interval: 5s
      timeout: 5s
      retries: 24
  bitcraze-redis:
    image: ${REDIS_IMAGE:-redis:7.4-alpine}
    environment:
      REDIS_PASSWORD: ${REDIS_PASSWORD:?Set REDIS_PASSWORD}
    command: [sh, -c, 'exec redis-server --appendonly yes --maxmemory 256mb --maxmemory-policy noeviction --requirepass "$$REDIS_PASSWORD"']
    volumes: [redis-data:/data]
    restart: unless-stopped
    logging: *logging
    networks: [service]
    healthcheck:
      test: [CMD-SHELL, 'REDISCLI_AUTH="$$REDIS_PASSWORD" redis-cli ping | grep -q PONG']
      interval: 5s
      timeout: 5s
      retries: 24
networks:
  service:
    ipam:
      config: [{subnet: 172.30.74.0/24, gateway: 172.30.74.1}]
volumes:
  db-data:
  redis-data:
secrets:
  postgres_admin:
    file: ./secrets/postgres-admin
YAML
    cat > "$INSTALL_DIR/postgres-init.sh" <<'SH'
#!/bin/sh
set -eu
[ "$APP_POSTGRES_USER" != "$POSTGRES_USER" ] || exit 1
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" \
  --set=app_user="$APP_POSTGRES_USER" --set=app_password="$APP_POSTGRES_PASSWORD" --set=app_db="$POSTGRES_DB" <<'SQL'
CREATE ROLE :"app_user" LOGIN PASSWORD :'app_password' NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION;
REVOKE CONNECT ON DATABASE :"app_db" FROM PUBLIC;
GRANT CONNECT ON DATABASE :"app_db" TO :"app_user";
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE, CREATE ON SCHEMA public TO :"app_user";
SQL
SH
    chmod 644 "$INSTALL_DIR/postgres-init.sh" "$INSTALL_DIR/compose.yml"
}

install_dependencies() {
    # Supported apt-based hosts; do not replace an existing Docker installation.
    # shellcheck source=/dev/null
    . /etc/os-release
    case "$ID:$VERSION_ID" in
        ubuntu:24.04|ubuntu:22.04|debian:12|debian:13) ;;
        *) fail 'Поддерживаются Ubuntu 22.04/24.04 и Debian 12/13.' ;;
    esac
    apt-get update
    apt-get install -y ca-certificates curl openssl python3 iproute2 util-linux
    if ! command -v docker >/dev/null; then
        install -m 755 -d /etc/apt/keyrings
        curl --fail --silent --show-error --location "https://download.docker.com/linux/$ID/gpg" -o /etc/apt/keyrings/docker.asc
        chmod a+r /etc/apt/keyrings/docker.asc
        printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/%s %s stable\n' \
          "$(dpkg --print-architecture)" "$ID" "$VERSION_CODENAME" > /etc/apt/sources.list.d/bitcraze-docker.list
        apt-get update
        apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
        systemctl enable --now docker
    fi
    docker info >/dev/null 2>&1 || fail 'Docker установлен, но служба недоступна.'
    docker compose version >/dev/null 2>&1 || fail 'Установите Docker Compose plugin из того же источника, что Docker.'
    if [[ -n $(ss -H -ltn '( sport = :80 or sport = :443 )') ]] && ! systemctl is-active --quiet nginx; then
        fail 'Порты 80/443 заняты другим прокси. Этот установщик использует системный Nginx; работающий прокси не остановлен.'
    fi
    apt-get install -y nginx certbot
}

telegram_username() {
    printf '%s' "$1" | python3 -c '
import json, sys, urllib.request
try:
    token = sys.stdin.read()
    with urllib.request.urlopen("https://api.telegram.org/bot" + token + "/getMe", timeout=20) as response:
        data = json.load(response)
    if not data.get("ok") or not data["result"].get("is_bot"):
        raise ValueError()
    print(data["result"]["username"])
except Exception:
    raise SystemExit("Не удалось проверить токен через Telegram getMe")'
}

collect_settings() {
    local base webhook_domain api_domain admin_domain docs_domain email namespace version
    local main_token support_token main_username support_username admin_id panel_url panel_key enable_yoo
    ask base 'Основной домен, например example.com'
    valid_domain "$base" || fail 'Введите доменное имя без https:// и пути.'
    ask webhook_domain 'Домен webhook' "webhook.$base"
    ask api_domain 'Домен API' "api.$base"
    ask admin_domain 'Домен админки' "admin.$base"
    ask docs_domain 'Домен документов' "doc.$base"
    local domain
    for domain in "$webhook_domain" "$api_domain" "$admin_domain" "$docs_domain"; do
        valid_domain "$domain" || fail "Недопустимое доменное имя: $domain"
    done
    [[ $(printf '%s\n' "$webhook_domain" "$api_domain" "$admin_domain" "$docs_domain" | sort -u | wc -l) == 4 ]] || fail 'Для четырёх сервисов нужны разные домены.'
    ask email 'Email для сертификата HTTPS'
    [[ $email =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ && $email != -* ]] || fail 'Некорректный email.'
    ask namespace 'Путь образов в GHCR' 'ghcr.io/consolepro'
    [[ $namespace =~ ^ghcr\.io/[a-z0-9][a-z0-9._/-]*[a-z0-9]$ && $namespace != *..* && $namespace != *//* ]] || fail 'Некорректный namespace GHCR.'
    ask version 'Версия выпущенных образов, без v (например 1.0.0)'
    valid_version "$version" || fail 'Нужен конкретный тег образа, не latest.'
    ask_secret main_token 'Токен основного Telegram-бота'
    ask_secret support_token 'Токен отдельного бота поддержки'
    [[ $main_token != "$support_token" ]] || fail 'Нужны два разных Telegram-бота.'
    main_username=$(telegram_username "$main_token") || fail 'Проверьте токен основного бота.'
    support_username=$(telegram_username "$support_token") || fail 'Проверьте токен поддержки.'
    ask admin_id 'Telegram ID администратора'
    [[ $admin_id =~ ^[1-9][0-9]{0,15}$ ]] || fail 'Нужен числовой Telegram ID.'
    ask panel_url 'HTTPS-адрес панели Remnawave'
    python3 - "$panel_url" <<'PY'
import sys, urllib.parse
p=urllib.parse.urlsplit(sys.argv[1])
if p.scheme != 'https' or not p.hostname or p.username or p.password or p.query or p.fragment or p.path.rstrip('/') not in ('', '/api'):
    raise SystemExit('Нужен HTTPS URL панели, без логина и параметров')
PY
    ask_secret panel_key 'API-ключ панели Remnawave'
    ask enable_yoo 'Настроить YooKassa сейчас? y/n' n
    [[ $enable_yoo == y || $enable_yoo == n ]] || fail 'Введите y или n.'
    local shop_id='' yoo_key='' receipt_email=''
    if [[ $enable_yoo == y ]]; then
        ask shop_id 'YooKassa shop ID'
        [[ $shop_id =~ ^[0-9]+$ ]] || fail 'shop ID должен быть числом.'
        ask_secret yoo_key 'YooKassa secret key'
        ask receipt_email 'Email для чеков'
    fi
    # Commit the full environment atomically after all interactive input succeeds.
    local ENV_FILE="$INSTALL_DIR/.env.new"
    : > "$ENV_FILE"
    env_set BOT_IMAGE "$namespace/bitcraze-bot:$version"
    env_set INSTALLER_SCHEMA 1
    env_set ADMIN_IMAGE "$namespace/bitcraze-admin:$version"
    env_set IMAGE_NAMESPACE "$namespace"
    env_set IMAGE_VERSION "$version"
    env_set POSTGRES_IMAGE 'postgres:17'
    env_set REDIS_IMAGE 'redis:7.4-alpine'
    env_set BOT_MODE production
    env_set BOT_TOKEN "$main_token"
    env_set MAIN_BOT_USERNAME "$main_username"
    env_set ADMIN_IDS "$admin_id"
    env_set ADMIN_WEB_USER_ID "$admin_id"
    env_set ADMIN_WEB_USERNAME admin
    env_set WEBHOOK_BASE_URL "https://$webhook_domain"
    env_set PUBLIC_SITE_URL "https://$docs_domain"
    env_set TELEGRAM_WEBHOOK_PATH /telegram
    env_set WEB_SERVER_HOST 0.0.0.0
    env_set WEB_SERVER_PORT 8080
    env_set SUPPORT_BOT_TOKEN "$support_token"
    env_set SUPPORT_BOT_MODE webhook
    env_set SUPPORT_WEB_SERVER_PORT 8082
    env_set SUPPORT_LINK "https://t.me/$support_username"
    env_set POSTGRES_USER bitcraze
    env_set POSTGRES_DB bitcraze
    env_set POSTGRES_HOST bitcraze-db
    env_set POSTGRES_PORT 5432
    env_set POSTGRES_PASSWORD "$(secret)"
    env_set REDIS_HOST bitcraze-redis
    env_set REDIS_PORT 6379
    env_set REDIS_DB 0
    env_set REDIS_PASSWORD "$(secret)"
    env_set TELEGRAM_WEBHOOK_SECRET "$(secret)"
    env_set SUPPORT_WEBHOOK_SECRET "$(secret)"
    env_set PANEL_WEBHOOK_SECRET "$(secret)"
    env_set PANEL_API_URL "$panel_url"
    env_set PANEL_API_KEY "$panel_key"
    env_set API_ENABLED True
    env_set API_REQUIRE_HTTPS True
    env_set API_TRUSTED_PROXY_CIDRS '172.30.74.1/32,172.30.74.10/32'
    env_set API_CORS_ORIGINS "https://$admin_domain"
    env_set ACCOUNT_DEV_LOGIN_ENABLED False
    env_set ACCOUNT_WEB_AUTH_ENABLED False
    env_set YOOKASSA_ENABLED "$([[ $enable_yoo == y ]] && printf True || printf False)"
    env_set YOOKASSA_SHOP_ID "$shop_id"
    env_set YOOKASSA_SECRET_KEY "$yoo_key"
    env_set YOOKASSA_DEFAULT_RECEIPT_EMAIL "$receipt_email"
    env_set YOOKASSA_RETURN_URL "https://t.me/$main_username"
    env_set YOOKASSA_AUTOPAYMENTS_ENABLED False
    env_set STARS_ENABLED False
    env_set CRYPTOPAY_ENABLED False
    env_set PLATEGA_ENABLED False
    env_set LOG_STORE_MESSAGE_CONTENT False
    env_set LOG_STORE_RAW_UPDATES False
    env_set INSTALL_WEBHOOK_DOMAIN "$webhook_domain"
    env_set INSTALL_API_DOMAIN "$api_domain"
    env_set INSTALL_ADMIN_DOMAIN "$admin_domain"
    env_set INSTALL_DOCS_DOMAIN "$docs_domain"
    env_set INSTALL_CERT_EMAIL "$email"
    install -m 700 -d "$INSTALL_DIR/secrets"
    # Resume an interrupted initial configuration without rotating this credential.
    if [[ ! -s $INSTALL_DIR/secrets/postgres-admin ]]; then secret > "$INSTALL_DIR/secrets/postgres-admin"; fi
    chmod 600 "$INSTALL_DIR/secrets/postgres-admin"
    mv -- "$ENV_FILE" "$INSTALL_DIR/.env"
    unset main_token support_token panel_key yoo_key
}

registry_login() {
    local username token
    ask username 'GitHub login для доступа к приватным образам'
    ask_secret token 'GitHub PAT classic с правом read:packages'
    install -m 700 -d "$INSTALL_DIR/.docker"
    printf '%s' "$token" | docker --config "$INSTALL_DIR/.docker" login ghcr.io -u "$username" --password-stdin
    chmod 600 "$INSTALL_DIR/.docker/config.json"
    unset token
}

render_nginx() {
    local webhook_domain api_domain admin_domain docs_domain domain target mode=${1:-https}
    webhook_domain=$(env_get INSTALL_WEBHOOK_DOMAIN)
    api_domain=$(env_get INSTALL_API_DOMAIN)
    admin_domain=$(env_get INSTALL_ADMIN_DOMAIN)
    docs_domain=$(env_get INSTALL_DOCS_DOMAIN)
    for domain in "$webhook_domain" "$api_domain" "$admin_domain" "$docs_domain"; do
        valid_domain "$domain" || fail 'Повреждены настройки доменов.'
    done
    target="$INSTALL_DIR/nginx.conf"
    cat > "$target" <<NGINX
# Managed by BitCraze installer
log_format bitcraze_privacy '\$remote_addr [\$time_local] "\$request_method \$uri \$server_protocol" \$status \$body_bytes_sent';
server {
    listen 80;
    server_name $webhook_domain $api_domain $admin_domain $docs_domain;
    access_log /var/log/nginx/bitcraze-access.log bitcraze_privacy;
    location /.well-known/acme-challenge/ { root /var/www/letsencrypt; }
NGINX
    if [[ $mode == http ]]; then
        printf '    location / { return 404; }\n}\n' >> "$target"
        return
    fi
    # Nginx variables must remain literal.
    # shellcheck disable=SC2016
    printf '    location / { return 301 https://$host$request_uri; }\n}\n' >> "$target"
    for domain in "$webhook_domain" "$api_domain" "$admin_domain" "$docs_domain"; do
        cat >> "$target" <<NGINX
server {
    listen 443 ssl;
    server_name $domain;
    ssl_certificate /etc/letsencrypt/live/bitcraze/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/bitcraze/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;
    server_tokens off;
    add_header Strict-Transport-Security "max-age=31536000" always;
    add_header X-Content-Type-Options nosniff always;
    access_log /var/log/nginx/bitcraze-access.log bitcraze_privacy;
    client_max_body_size 8m;
    client_body_timeout 10s;
    proxy_read_timeout 75s;
    proxy_set_header Host \$host;
    proxy_set_header X-Forwarded-Proto \$scheme;
    proxy_set_header X-Forwarded-For \$remote_addr;
NGINX
        case "$domain" in
            "$webhook_domain")
                local path port
                for path in telegram support panel yookassa cryptopay platega; do
                    port=8080; [[ $path != support ]] || port=8082
                    printf '    location = /%s { limit_except POST { deny all; } proxy_pass http://127.0.0.1:%s; }\n' "$path" "$port" >> "$target"
                done
                printf '    location / { return 404; }\n' >> "$target"
                ;;
            "$api_domain") printf '    location /api/ { proxy_pass http://127.0.0.1:8080; }\n    location / { return 404; }\n' >> "$target" ;;
            "$docs_domain") printf '    location /pages/ { limit_except GET { deny all; } proxy_pass http://127.0.0.1:8080; }\n    location / { return 404; }\n' >> "$target" ;;
            "$admin_domain") cat >> "$target" <<'NGINX'
    location / {
        proxy_pass http://127.0.0.1:8083;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 75s;
    }
NGINX
                ;;
        esac
        printf '}\n' >> "$target"
    done
    chmod 644 "$target"
}

apply_nginx() {
    local previous="$INSTALL_DIR/nginx.previous.conf"
    if [[ -f $NGINX_CONF ]]; then
        head -n 1 "$NGINX_CONF" | grep -qx '# Managed by BitCraze installer' || fail "$NGINX_CONF уже существует и не принадлежит установщику."
        cp -- "$NGINX_CONF" "$previous"
    fi
    install -m 644 "$INSTALL_DIR/nginx.conf" "$NGINX_CONF"
    if ! nginx -t; then
        if [[ -f $previous ]]; then cp -- "$previous" "$NGINX_CONF"; else rm -f -- "$NGINX_CONF"; fi
        fail 'Nginx не принял конфигурацию; предыдущая восстановлена.'
    fi
    systemctl enable --now nginx
    systemctl reload nginx
}

setup_https() {
    local domain
    install -m 755 -d /var/www/letsencrypt
    render_nginx http
    apply_nginx
    local -a domains=()
    for domain in INSTALL_WEBHOOK_DOMAIN INSTALL_API_DOMAIN INSTALL_ADMIN_DOMAIN INSTALL_DOCS_DOMAIN; do
        domains+=(-d "$(env_get "$domain")")
    done
    certbot certonly --non-interactive --agree-tos --webroot -w /var/www/letsencrypt \
      --email "$(env_get INSTALL_CERT_EMAIL)" --cert-name bitcraze "${domains[@]}"
    render_nginx https
    apply_nginx
    install -m 755 -d /etc/letsencrypt/renewal-hooks/deploy
    printf '#!/bin/sh\nnginx -t && systemctl reload nginx\n' > /etc/letsencrypt/renewal-hooks/deploy/bitcraze-nginx
    chmod 755 /etc/letsencrypt/renewal-hooks/deploy/bitcraze-nginx
    systemctl enable --now certbot.timer
}

setup_admin() {
    if [[ -n $(env_get ADMIN_WEB_PASSWORD_HASH) && -n $(env_get ADMIN_WEB_TOTP_SECRET) ]]; then return; fi
    if [[ ! -s $INSTALL_DIR/credentials.txt ]]; then
        say 'Создание администратора и генерация пароля/TOTP...'
        dc run --rm --no-deps -T bitcraze-shop python -m scripts.admin_setup \
          --user-id "$(env_get ADMIN_WEB_USER_ID)" --username admin --totp --generate > "$INSTALL_DIR/credentials.pending"
        chmod 600 "$INSTALL_DIR/credentials.pending"
        mv -- "$INSTALL_DIR/credentials.pending" "$INSTALL_DIR/credentials.txt"
    fi
    local line value
    while IFS= read -r line; do
        case "$line" in
            ADMIN_WEB_PASSWORD_HASH=*)
                value=${line#*=}; value=${value#\'}; value=${value%\'}
                env_set ADMIN_WEB_PASSWORD_HASH "$value" ;;
            ADMIN_WEB_TOTP_SECRET=*) env_set ADMIN_WEB_TOTP_SECRET "${line#*=}" ;;
        esac
    done < "$INSTALL_DIR/credentials.txt"
    [[ -n $(env_get ADMIN_WEB_PASSWORD_HASH) && -n $(env_get ADMIN_WEB_TOTP_SECRET) ]] || fail 'Не удалось сохранить данные администратора.'
    printf '\nPANEL_WEBHOOK_SECRET=%s\n' "$(env_get PANEL_WEBHOOK_SECRET)" >> "$INSTALL_DIR/credentials.txt"
}

backup() {
    local stamp folder
    stamp=$(date -u +%Y%m%dT%H%M%SZ)-$$
    folder="$INSTALL_DIR/backups/$stamp"
    install -m 700 -d "$folder"
    # These variables belong to the container.
    # shellcheck disable=SC2016
    dc exec -T bitcraze-db sh -c 'exec pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc' > "$folder/database.dump.pending"
    [[ -s $folder/database.dump.pending ]] || fail 'Резервная копия базы пуста.'
    dc exec -T bitcraze-db pg_restore --list < "$folder/database.dump.pending" > /dev/null
    mv -- "$folder/database.dump.pending" "$folder/database.dump"
    local -a files=(.env compose.yml postgres-init.sh secrets install.sh)
    [[ ! -f $INSTALL_DIR/credentials.txt ]] || files+=(credentials.txt)
    [[ ! -f $INSTALL_DIR/nginx.conf ]] || files+=(nginx.conf)
    tar -czf "$folder/settings.tar.gz" -C "$INSTALL_DIR" -- "${files[@]}"
    chmod 600 "$folder/database.dump" "$folder/settings.tar.gz"
    say "Копия сохранена: $folder. Скопируйте её на защищённый носитель вне сервера."
}

install_project() {
    [[ ! -f $INSTALL_DIR/.installed ]] || fail 'Проект уже установлен. Для обновления используйте bitcraze update.'
    install_dependencies
    if [[ -f $INSTALL_DIR/.env ]]; then
        [[ $(env_get INSTALLER_SCHEMA) == 1 ]] || fail 'Найден .env другого развёртывания. Он не изменён; для новой установки нужен чистый каталог.'
        say 'Найдены настройки незавершённой установки: использую их без замены секретов.'
        [[ -s $INSTALL_DIR/secrets/postgres-admin ]] || fail 'Отсутствует секрет PostgreSQL; восстановите его, не генерируйте заново для существующей базы.'
    else
        [[ -z $(find "$INSTALL_DIR" -mindepth 1 -maxdepth 1 ! -name .lock ! -name .env.new ! -name .env.pending ! -name secrets -print -quit) ]] || fail 'Каталог не пуст. Выберите чистый каталог через BITCRAZE_DIR или сохраните старую установку.'
        collect_settings
    fi
    write_templates
    registry_login
    dc config --quiet
    say 'Скачивание приватных образов...'
    dc pull
    setup_https
    dc up -d --wait --wait-timeout 180 bitcraze-db bitcraze-redis
    dc run --rm --no-deps -T bitcraze-shop python -m scripts.migrate
    setup_admin
    dc up -d --wait --wait-timeout 240 bitcraze-shop support-bot admin
    curl --fail --silent --show-error http://127.0.0.1:8080/readyz > /dev/null
    curl --fail --silent --show-error http://127.0.0.1:8082/readyz > /dev/null
    local script
    script=$(readlink -f -- "${BASH_SOURCE[0]}")
    [[ $script == "$INSTALL_DIR/install.sh" ]] || install -m 700 "$script" "$INSTALL_DIR/install.sh"
    ln -sfn -- "$INSTALL_DIR/install.sh" /usr/local/bin/bitcraze
    touch "$INSTALL_DIR/.installed"
    say "Готово. Админка: https://$(env_get INSTALL_ADMIN_DOMAIN)"
    say "Пароль, TOTP и секрет панели: $INSTALL_DIR/credentials.txt (доступ root)."
    say "В панели настройте webhook $(env_get WEBHOOK_BASE_URL)/panel и секрет из credentials.txt."
    say "Если включена YooKassa, её webhook: $(env_get WEBHOOK_BASE_URL)/yookassa."
    say 'Mini App выключен. Настройте тарифы/сквады и проверьте оплату перед продажами.'
}

update_project() {
    local version namespace old_version
    ask version 'Новая версия образов (без v)'
    valid_version "$version" || fail 'Недопустимый тег версии.'
    namespace=$(env_get IMAGE_NAMESPACE)
    old_version=$(env_get IMAGE_VERSION)
    [[ $version != "$old_version" ]] || fail 'Эта версия уже настроена; используйте новый тег.'
    # Fetch images before changing any running service or settings.
    docker --config "$INSTALL_DIR/.docker" pull "$namespace/bitcraze-bot:$version"
    docker --config "$INSTALL_DIR/.docker" pull "$namespace/bitcraze-admin:$version"
    backup
    cp -- "$INSTALL_DIR/.env" "$INSTALL_DIR/.env.previous"
    env_set BOT_IMAGE "$namespace/bitcraze-bot:$version"
    env_set ADMIN_IMAGE "$namespace/bitcraze-admin:$version"
    env_set IMAGE_VERSION "$version"
    dc config --quiet
    dc stop -t 30 bitcraze-shop support-bot
    if ! dc run --rm --no-deps -T bitcraze-shop python -m scripts.migrate; then
        fail "Миграция не прошла. Боты остановлены, предыдущие настройки в $INSTALL_DIR/.env.previous. Проверьте БД перед возвратом старой версии."
    fi
    dc up -d --no-deps --force-recreate --wait --wait-timeout 240 bitcraze-shop support-bot
    dc up -d --no-deps --force-recreate --wait --wait-timeout 120 admin
    say 'Обновление завершено. Проверьте меню, вход и оплату.'
}

main() {
    require_root
    install -m 700 -d "$INSTALL_DIR"
    command -v flock >/dev/null || fail 'Установите util-linux (flock).'
    local action=${1:-install}
    if [[ $action != status && $action != logs ]]; then
        exec 9> "$INSTALL_DIR/.lock"
        flock -n 9 || fail 'Другой процесс BitCraze уже выполняется.'
    fi
    trap 'printf "\nОперация остановлена (строка %s). Настройки и данные сохранены.\n" "$LINENO" >&2' ERR
    if [[ $action != install && ! -f $INSTALL_DIR/.env ]]; then fail 'Сначала выполните установку.'; fi
    case "$action" in
        install) install_project ;;
        update) update_project ;;
        start) dc up -d --wait --wait-timeout 240 ;;
        stop) dc stop -t 30 ;;
        status) dc ps ;;
        logs) dc logs -f --tail 100 bitcraze-shop support-bot admin ;;
        backup) backup ;;
        login) registry_login ;;
        *) fail 'Команды: install, update, start, stop, status, logs, backup, login.' ;;
    esac
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
