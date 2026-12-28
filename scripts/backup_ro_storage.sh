#!/usr/bin/env bash
# =============================================================================
# Ежедневное резервное копирование InfluxDB 2.x и retained-базы Mosquitto
# Управляется через systemd-таймер ro-backup.timer (03:15 ежедневно)
# =============================================================================
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SECRETS_ENV="${RO_SECRETS_ENV:-/srv/ro_system/secrets/stack.env}"
BACKUP_ROOT="/srv/ro_system/backups"
RETENTION_DAYS=30
TS="$(date +%Y%m%d_%H%M%S)"
DEST_INFLUX="/backups/influx_${TS}"
DEST_HOST="${BACKUP_ROOT}/ro_backup_${TS}.tar.gz"

if [[ -f "${SECRETS_ENV}" ]]; then
    # shellcheck disable=SC1090
    source "${SECRETS_ENV}"
elif [[ -f "${REPO_DIR}/.env" ]]; then
    # shellcheck disable=SC1091
    source "${REPO_DIR}/.env"
fi

mkdir -p "${BACKUP_ROOT}"
trap 'rm -rf "${BACKUP_ROOT}/influx_${TS}"' EXIT

echo "[$(date -Is)] 1/3 Создание горячего снимка InfluxDB 2.x..."
if ! docker exec ro_influxdb influx backup "${DEST_INFLUX}" --token "${INFLUXDB_ADMIN_TOKEN}"; then
    echo "[$(date -Is)] Повторная попытка снимка через 10 с (ожидание открытия TSM-шарда)..."
    rm -rf "${BACKUP_ROOT}/influx_${TS}"
    sleep 10
    docker exec ro_influxdb influx backup "${DEST_INFLUX}" --token "${INFLUXDB_ADMIN_TOKEN}"
fi

echo "[$(date -Is)] 2/3 Упаковка снимка InfluxDB и базы retained-сообщений Mosquitto..."
tar -czf "${DEST_HOST}" \
    -C "${BACKUP_ROOT}" "influx_${TS}" \
    -C /srv/ro_system/mosquitto data

rm -rf "${BACKUP_ROOT}/influx_${TS}"

if id roSystem >/dev/null 2>&1; then
    chown roSystem:roSystem "${DEST_HOST}"
fi
chmod 0640 "${DEST_HOST}"

echo "[$(date -Is)] 3/3 Очистка архивов старше ${RETENTION_DAYS} суток..."
find "${BACKUP_ROOT}" -maxdepth 1 -name "ro_backup_*.tar.gz" -mtime "+${RETENTION_DAYS}" -delete

echo "[$(date -Is)] Готово: ${DEST_HOST} ($(du -h "${DEST_HOST}" | cut -f1))"
