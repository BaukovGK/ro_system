#!/usr/bin/env bash
# =============================================================================
# Автоматическое развёртывание серверного стека RO_system на Orange Pi 5
# (Eclipse Mosquitto 2.0 + InfluxDB 2.7 + Telegraf 1.32 + Nginx OTA +
#  Python venv RS-485 CLI + systemd-таймеры бэкапа и Git-автообновления)
#
# Запуск на Orange Pi 5 (от roSystem или root):
#   chmod +x scripts/*.sh tools/*.py
#   ./scripts/bootstrap_orangepi.sh
#
# Флаги:
#   --force-regen   Перегенерировать пароли MQTT и файл secrets/passwd
#   --skip-avahi    Не настраивать имя хоста ro-server / avahi-daemon
# =============================================================================
set -euo pipefail

FORCE_REGEN=0
SKIP_AVAHI=0
for arg in "$@"; do
    case "$arg" in
        --force-regen) FORCE_REGEN=1 ;;
        --skip-avahi)  SKIP_AVAHI=1 ;;
        -h|--help)
            sed -n '2,15p' "$0"
            exit 0
            ;;
        *)
            echo "Неизвестный параметр: $arg" >&2
            exit 1
            ;;
    esac
done

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRV_ROOT="${RO_SRV_ROOT:-/srv/ro_system}"
REPO_DIR="${SRV_ROOT}/repo"
SECRETS_DIR="${SRV_ROOT}/secrets"
VENV_DIR="${SRV_ROOT}/venv"
CREDS_ENV="${SECRETS_DIR}/CREDENTIALS.env"
CREDS_TXT="${SECRETS_DIR}/CREDENTIALS.txt"
STACK_ENV="${SECRETS_DIR}/stack.env"
UPDATER_ENV="${SECRETS_DIR}/updater.env"

SUDO=""
if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    SUDO="sudo"
fi

APP_USER="roSystem"
if ! id "${APP_USER}" >/dev/null 2>&1; then
    APP_USER="${SUDO_USER:-$(id -un)}"
fi

echo "====================================================================="
echo " [RO_system] Автонастройка сервера телеметрии, MQTT и Git-обновления"
echo "====================================================================="

for bin in docker git openssl awk jq python3 curl; do
    if ! command -v "$bin" >/dev/null 2>&1; then
        echo "[ОШИБКА] Не найдена утилита '$bin'." >&2
        exit 1
    fi
done

# 1. Каталоги на NVMe SSD
echo "[1/8] Подготовка структуры каталогов в ${SRV_ROOT}..."
$SUDO mkdir -p \
    "${REPO_DIR}" \
    "${SECRETS_DIR}" \
    "${SRV_ROOT}/mosquitto/auth" \
    "${SRV_ROOT}/mosquitto/data" \
    "${SRV_ROOT}/mosquitto/log" \
    "${SRV_ROOT}/influxdb/data" \
    "${SRV_ROOT}/influxdb/config" \
    "${SRV_ROOT}/ota" \
    "${SRV_ROOT}/backups"

if command -v findmnt >/dev/null 2>&1; then
    MNT_SRC="$(findmnt -no SOURCE -T "${SRV_ROOT}" 2>/dev/null || true)"
    echo "  Носитель данных ${SRV_ROOT}: ${MNT_SRC:-OK}"
fi

if [[ "${SRC_DIR}" != "${REPO_DIR}" ]]; then
    echo "  Синхронизация файлов из ${SRC_DIR} -> ${REPO_DIR}..."
    $SUDO cp -a "${SRC_DIR}/." "${REPO_DIR}/"
fi

$SUDO chown -R "${APP_USER}:${APP_USER}" "${REPO_DIR}" "${SECRETS_DIR}" "${SRV_ROOT}/ota" "${SRV_ROOT}/backups"
$SUDO chmod 0700 "${SECRETS_DIR}"
$SUDO chmod +x "${REPO_DIR}/scripts/"*.sh "${REPO_DIR}/tools/"*.py

# Права для контейнера eclipse-mosquitto:2.0 (UID:GID = 1883:1883)
$SUDO chown -R 1883:1883 "${SRV_ROOT}/mosquitto"
$SUDO chmod 0750 "${SRV_ROOT}/mosquitto/auth" "${SRV_ROOT}/mosquitto/data" "${SRV_ROOT}/mosquitto/log"

# 2. mDNS (ro-server.local) и udev RS-485
if [[ "${SKIP_AVAHI}" -eq 0 ]]; then
    echo "[2/8] Проверка mDNS (ro-server.local) и udev-правил RS-485..."
    if command -v hostnamectl >/dev/null 2>&1; then
        CUR_HOST="$(hostnamectl --static 2>/dev/null || hostname)"
        if [[ "${CUR_HOST}" != "ro-server" ]]; then
            $SUDO hostnamectl set-hostname ro-server || true
        fi
    fi
    if command -v systemctl >/dev/null 2>&1; then
        $SUDO systemctl enable --now avahi-daemon >/dev/null 2>&1 || true
    fi
fi

if [[ -f "${REPO_DIR}/udev/99-ro-rs485.rules" && -d /etc/udev/rules.d ]]; then
    $SUDO install -m 0644 "${REPO_DIR}/udev/99-ro-rs485.rules" /etc/udev/rules.d/99-ro-rs485.rules
    $SUDO udevadm control --reload-rules || true
    $SUDO udevadm trigger || true
fi

# 3. Python venv и консольная утилита RS-485 (ro-rs485)
echo "[3/8] Настройка Python-окружения RS-485 (${VENV_DIR})..."
if [[ ! -x "${VENV_DIR}/bin/python" ]]; then
    $SUDO -u "${APP_USER}" python3 -m venv --system-site-packages "${VENV_DIR}"
fi
if ! "${VENV_DIR}/bin/python" -c "import serial" >/dev/null 2>&1; then
    $SUDO -u "${APP_USER}" "${VENV_DIR}/bin/pip" install -q -r "${REPO_DIR}/tools/requirements.txt"
fi

$SUDO tee /usr/local/bin/ro-rs485 >/dev/null <<EOF
#!/usr/bin/env bash
exec "${VENV_DIR}/bin/python" "${REPO_DIR}/tools/ro_usb_rs485_cli.py" "\$@"
EOF
$SUDO chmod 0755 /usr/local/bin/ro-rs485

$SUDO tee /usr/local/bin/ro-ota >/dev/null <<EOF
#!/usr/bin/env bash
exec "${REPO_DIR}/scripts/deploy_ota.sh" "\$@"
EOF
$SUDO chmod 0755 /usr/local/bin/ro-ota

# 4. Учётные данные и секреты (вне Git)
echo "[4/8] Подготовка учётных данных и секретов в ${SECRETS_DIR}..."
gen_pass() {
    openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 20
}

if [[ -f "${CREDS_ENV}" && "${FORCE_REGEN}" -eq 0 ]]; then
    echo "  Найден существующий ${CREDS_ENV} — переиспользуем сохранённые пароли."
    # shellcheck disable=SC1090
    source "${CREDS_ENV}"
else
    MQTT_PLC_USER="ro_plant"
    MQTT_PLC_PASSWORD="$(gen_pass)"
    MQTT_HMI_USER="ro_hmi"
    MQTT_HMI_PASSWORD="$(gen_pass)"
    MQTT_TELEGRAF_USER="telegraf"
    MQTT_TELEGRAF_PASSWORD="$(gen_pass)"
    MQTT_HA_USER="homeassistant"
    MQTT_HA_PASSWORD="$(gen_pass)"

    INFLUXDB_ADMIN_USER="ro_admin"
    INFLUXDB_ADMIN_PASSWORD="$(gen_pass)"
    INFLUXDB_ORG="ro_plant_org"
    INFLUXDB_BUCKET_RAW="ro_telemetry_raw"
    INFLUXDB_RETENTION_RAW="90d"
    INFLUXDB_ADMIN_TOKEN="$(openssl rand -hex 32)"
    INFLUXDB_TELEGRAF_TOKEN="${INFLUXDB_ADMIN_TOKEN}"
    INFLUXDB_ANALYST_TOKEN=""
fi

write_stack_env() {
    $SUDO tee "${STACK_ENV}" >/dev/null <<EOF
RO_SECRETS_DIR=${SECRETS_DIR}
INFLUXDB_ADMIN_USER=${INFLUXDB_ADMIN_USER}
INFLUXDB_ADMIN_PASSWORD=${INFLUXDB_ADMIN_PASSWORD}
INFLUXDB_ORG=${INFLUXDB_ORG}
INFLUXDB_BUCKET_RAW=${INFLUXDB_BUCKET_RAW}
INFLUXDB_RETENTION_RAW=${INFLUXDB_RETENTION_RAW}
INFLUXDB_ADMIN_TOKEN=${INFLUXDB_ADMIN_TOKEN}
INFLUXDB_TELEGRAF_TOKEN=${INFLUXDB_TELEGRAF_TOKEN}
MQTT_TELEGRAF_USER=${MQTT_TELEGRAF_USER}
MQTT_TELEGRAF_PASSWORD=${MQTT_TELEGRAF_PASSWORD}
EOF
    $SUDO chown "${APP_USER}:${APP_USER}" "${STACK_ENV}"
    $SUDO chmod 0600 "${STACK_ENV}"
    ln -sfn "${STACK_ENV}" "${REPO_DIR}/.env"
}

write_stack_env

if [[ ! -f "${UPDATER_ENV}" ]]; then
    $SUDO tee "${UPDATER_ENV}" >/dev/null <<'EOF'
# Конфигурация автомата обновления и сборки прошивок ro_git_updater.sh
SERVER_GIT_BRANCH="main"
FIRMWARE_UPDATE_MODE="build"
BUILD_JOBS="4"
# 0 = только компилировать .bin в /srv/ro_system/ota (отправка вручную: ro-ota deploy all)
# 1 = после сборки автоматически отправлять по сети, если плата online и ПЛК в режиме ожидания (idle)
AUTO_PUSH_OTA="0"

PLC_GITHUB_REPO="BaukovGK/esp32s3_main_controller"
PLC_GIT_BRANCH="dev"
PLC_IDF_TARGET="esp32s3"
PLC_TARGET_BIN="basic.bin"

HMI_GITHUB_REPO="BaukovGK/esp32p4_HMI_screen"
HMI_GIT_BRANCH="main"
HMI_IDF_TARGET="esp32p4"
HMI_TARGET_BIN="ro_hmi.bin"

GITHUB_TOKEN=""
EOF
    $SUDO chown "${APP_USER}:${APP_USER}" "${UPDATER_ENV}"
    $SUDO chmod 0600 "${UPDATER_ENV}"
fi

# 5. Пароли и ACL Mosquitto 2.0 (PBKDF2-SHA512) в /srv/ro_system/mosquitto/auth
echo "[5/8] Формирование файлов авторизации Mosquitto (mosquitto/auth/passwd и acl.conf)..."
MOSQ_AUTH_DIR="${SRV_ROOT}/mosquitto/auth"
$SUDO rm -f "${MOSQ_AUTH_DIR}/passwd"

docker run --rm --user 0:0 --entrypoint sh -v "${MOSQ_AUTH_DIR}:/etc/mosquitto_auth" eclipse-mosquitto:2.0 \
    -c "mosquitto_passwd -c -b /etc/mosquitto_auth/passwd '${MQTT_PLC_USER}' '${MQTT_PLC_PASSWORD}' && \
        mosquitto_passwd -b /etc/mosquitto_auth/passwd '${MQTT_HMI_USER}' '${MQTT_HMI_PASSWORD}' && \
        mosquitto_passwd -b /etc/mosquitto_auth/passwd '${MQTT_TELEGRAF_USER}' '${MQTT_TELEGRAF_PASSWORD}' && \
        mosquitto_passwd -b /etc/mosquitto_auth/passwd '${MQTT_HA_USER}' '${MQTT_HA_PASSWORD}' && \
        chown 1883:1883 /etc/mosquitto_auth/passwd && chmod 0600 /etc/mosquitto_auth/passwd"

$SUDO install -m 0600 -o 1883 -g 1883 "${REPO_DIR}/mosquitto/config/acl.conf" "${MOSQ_AUTH_DIR}/acl.conf"

if [[ ! -f "${SRV_ROOT}/ota/versions.json" ]]; then
    echo '{}' | $SUDO -u "${APP_USER}" tee "${SRV_ROOT}/ota/versions.json" >/dev/null
fi

# 6. Запуск контейнеров Docker Compose
echo "[6/8] Запуск контейнеров Docker Compose..."
cd "${REPO_DIR}"
docker compose up -d

echo -n "  Ожидание готовности InfluxDB (ro_influxdb)..."
for _ in $(seq 1 45); do
    HC="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}starting{{end}}' ro_influxdb 2>/dev/null || echo starting)"
    if [[ "${HC}" == "healthy" ]]; then
        echo " OK (healthy)"
        break
    fi
    echo -n "."
    sleep 2
done

HC_FINAL="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}unknown{{end}}' ro_influxdb 2>/dev/null || echo unknown)"
if [[ "${HC_FINAL}" != "healthy" ]]; then
    echo ""
    echo "[ОШИБКА] Контейнер ro_influxdb не вышел в статус healthy (статус: ${HC_FINAL})." >&2
    exit 1
fi

# 7. Архивный бакет ro_telemetry_1h, токены и Flux-задача ro_hourly_downsample
echo "[7/8] Настройка архивного бакета InfluxDB, токенов и почасовой агрегации Flux..."

ARCH_ID="$(docker exec ro_influxdb influx bucket list \
    --name ro_telemetry_1h --org "${INFLUXDB_ORG}" --token "${INFLUXDB_ADMIN_TOKEN}" \
    --hide-headers 2>/dev/null | awk 'NR==1{print $1}' || true)"

if [[ -z "${ARCH_ID}" ]]; then
    docker exec ro_influxdb influx bucket create \
        --name ro_telemetry_1h \
        --org "${INFLUXDB_ORG}" \
        --retention 0 \
        --token "${INFLUXDB_ADMIN_TOKEN}" >/dev/null
    ARCH_ID="$(docker exec ro_influxdb influx bucket list \
        --name ro_telemetry_1h --org "${INFLUXDB_ORG}" --token "${INFLUXDB_ADMIN_TOKEN}" \
        --hide-headers | awk 'NR==1{print $1}')"
    echo "  Создан бессрочный бакет ro_telemetry_1h (ID=${ARCH_ID})."
else
    echo "  Бакет ro_telemetry_1h уже существует (ID=${ARCH_ID})."
fi

RAW_ID="$(docker exec ro_influxdb influx bucket list \
    --name "${INFLUXDB_BUCKET_RAW}" --org "${INFLUXDB_ORG}" --token "${INFLUXDB_ADMIN_TOKEN}" \
    --hide-headers | awk 'NR==1{print $1}')"

if [[ "${INFLUXDB_TELEGRAF_TOKEN}" == "${INFLUXDB_ADMIN_TOKEN}" ]]; then
    NEW_TG_TOKEN="$(docker exec ro_influxdb influx auth create \
        --org "${INFLUXDB_ORG}" \
        --write-bucket "${RAW_ID}" \
        --description "telegraf_write_only_ro_raw" \
        --token "${INFLUXDB_ADMIN_TOKEN}" \
        --hide-headers | awk 'NR==1{print $3}')"
    if [[ -n "${NEW_TG_TOKEN}" ]]; then
        INFLUXDB_TELEGRAF_TOKEN="${NEW_TG_TOKEN}"
        write_stack_env
        docker compose up -d telegraf
        echo "  Выпущен и применён ограниченный write-only токен для Telegraf."
    fi
fi

if [[ -z "${INFLUXDB_ANALYST_TOKEN:-}" ]]; then
    INFLUXDB_ANALYST_TOKEN="$(docker exec ro_influxdb influx auth create \
        --org "${INFLUXDB_ORG}" \
        --read-bucket "${RAW_ID}" \
        --read-bucket "${ARCH_ID}" \
        --description "analyst_read_only_ro_buckets" \
        --token "${INFLUXDB_ADMIN_TOKEN}" \
        --hide-headers | awk 'NR==1{print $3}' || true)"
fi

EXISTING_TASK="$(docker exec ro_influxdb influx task list \
    --org "${INFLUXDB_ORG}" --token "${INFLUXDB_ADMIN_TOKEN}" \
    --hide-headers 2>/dev/null | grep -E "ro_hourly_downsample|ro_downsample_1h" || true)"

if [[ -z "${EXISTING_TASK}" ]]; then
    docker exec -i ro_influxdb influx task create \
        --org "${INFLUXDB_ORG}" \
        --token "${INFLUXDB_ADMIN_TOKEN}" - < "${REPO_DIR}/influxdb/downsample_1h.flux" >/dev/null
    echo "  Зарегистрирована почасовая задача агрегации ro_hourly_downsample."
else
    echo "  Задача почасовой агрегации уже активна."
fi

# 8. Установка systemd-таймеров (бэкап + Git-автообновление) и сохранение карточки доступов
echo "[8/8] Регистрация systemd-таймеров и сохранение карточки доступов..."
if command -v systemctl >/dev/null 2>&1 && [[ -d "${REPO_DIR}/systemd" ]]; then
    $SUDO rm -f /etc/cron.d/ro_system_backup
    $SUDO install -m 0644 \
        "${REPO_DIR}/systemd/ro-backup.service" \
        "${REPO_DIR}/systemd/ro-backup.timer" \
        "${REPO_DIR}/systemd/ro-git-updater.service" \
        "${REPO_DIR}/systemd/ro-git-updater.timer" \
        /etc/systemd/system/
    $SUDO systemctl daemon-reload
    $SUDO systemctl enable --now ro-backup.timer ro-git-updater.timer
fi

SERVER_IP="$(hostname -I 2>/dev/null | awk '{print $1}')"
SERVER_IP="${SERVER_IP:-192.168.88.250}"

$SUDO tee "${CREDS_ENV}" >/dev/null <<EOF
SERVER_IP='${SERVER_IP}'
MQTT_BROKER_URI='mqtt://${SERVER_IP}:1883'
MQTT_BROKER_MDNS_URI='mqtt://ro-server.local:1883'
OTA_BASE_URL='http://${SERVER_IP}:8088'
MQTT_PLC_USER='${MQTT_PLC_USER}'
MQTT_PLC_PASSWORD='${MQTT_PLC_PASSWORD}'
MQTT_HMI_USER='${MQTT_HMI_USER}'
MQTT_HMI_PASSWORD='${MQTT_HMI_PASSWORD}'
MQTT_TELEGRAF_USER='${MQTT_TELEGRAF_USER}'
MQTT_TELEGRAF_PASSWORD='${MQTT_TELEGRAF_PASSWORD}'
MQTT_HA_USER='${MQTT_HA_USER}'
MQTT_HA_PASSWORD='${MQTT_HA_PASSWORD}'
INFLUXDB_ADMIN_USER='${INFLUXDB_ADMIN_USER}'
INFLUXDB_ADMIN_PASSWORD='${INFLUXDB_ADMIN_PASSWORD}'
INFLUXDB_ORG='${INFLUXDB_ORG}'
INFLUXDB_BUCKET_RAW='${INFLUXDB_BUCKET_RAW}'
INFLUXDB_ADMIN_TOKEN='${INFLUXDB_ADMIN_TOKEN}'
INFLUXDB_TELEGRAF_TOKEN='${INFLUXDB_TELEGRAF_TOKEN}'
INFLUXDB_ANALYST_TOKEN='${INFLUXDB_ANALYST_TOKEN}'
EOF
$SUDO chown "${APP_USER}:${APP_USER}" "${CREDS_ENV}"
$SUDO chmod 0600 "${CREDS_ENV}"

$SUDO tee "${CREDS_TXT}" >/dev/null <<EOF
=====================================================================
 КАРТОЧКА ДОСТУПОВ СЕРВЕРА RO_SYSTEM (Orange Pi 5)
 Сформировано: $(date -Is)
=====================================================================

Сетевые адреса узлов:
  Сервер Orange Pi 5 : ${SERVER_IP}  (mDNS: ro-server.local)
  Home Assistant     : 192.168.88.249
  MQTT Mosquitto     : mqtt://${SERVER_IP}:1883  (mqtt://ro-server.local:1883)
  InfluxDB 2.7 UI    : http://${SERVER_IP}:8086  (http://ro-server.local:8086)
  Сервер прошивок OTA: http://${SERVER_IP}:8088  (/srv/ro_system/ota/)
  ПЛК ESP32-S3       : http://ro-plant.local/    (резерв DHCP: 192.168.88.20)
  Экран ESP32-P4 HMI : http://ro-hmi.local/      (резерв DHCP: 192.168.88.21)

Учётные записи MQTT (Mosquitto ACL):
  1) ПЛК ESP32-S3    : ${MQTT_PLC_USER} / ${MQTT_PLC_PASSWORD}
  2) Панель HMI      : ${MQTT_HMI_USER} / ${MQTT_HMI_PASSWORD}
  3) Telegraf (RO)   : ${MQTT_TELEGRAF_USER} / ${MQTT_TELEGRAF_PASSWORD}
  4) Home Assistant  : ${MQTT_HA_USER} / ${MQTT_HA_PASSWORD}

InfluxDB 2.7 (Организация: ${INFLUXDB_ORG}):
  Web UI логин/пароль: ${INFLUXDB_ADMIN_USER} / ${INFLUXDB_ADMIN_PASSWORD}
  Бакеты             : ${INFLUXDB_BUCKET_RAW} (90 сут), ro_telemetry_1h (бессрочно)
  Read-Only токен CSV: ${INFLUXDB_ANALYST_TOKEN}
  Admin токен        : ${INFLUXDB_ADMIN_TOKEN}

Сервисные команды на Orange Pi 5 (под пользователем roSystem):
  Утилита RS-485     : ro-rs485 scan --deep | ro-rs485 poll-all
  Ручной бэкап       : sudo systemctl start ro-backup.service
  Ручной Git-апдейт  : sudo systemctl start ro-git-updater.service
  Привязка ПЛК и HMI : ${REPO_DIR}/scripts/provision_devices.sh
=====================================================================
EOF
$SUDO chown "${APP_USER}:${APP_USER}" "${CREDS_TXT}"
$SUDO chmod 0600 "${CREDS_TXT}"

echo ""
echo "ГОТОВО! Все сервисы запущены, доступы сохранены в ${CREDS_TXT}."
