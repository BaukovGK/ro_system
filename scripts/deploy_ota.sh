#!/usr/bin/env bash
# =============================================================================
# Сетевая отправка скомпилированных OTA-прошивок с Orange Pi 5 на контроллеры:
#   - ПЛК ESP32-S3 (ro-plant.local / 192.168.88.20) <- /srv/ro_system/ota/basic.bin
#   - Экран ESP32-P4 HMI (ro-hmi.local / 192.168.88.21) <- /srv/ro_system/ota/ro_hmi.bin
#
# Примеры запуска (через симлинк ro-ota или напрямую):
#   ro-ota status                      # Проверить статус плат и готовых бинарников
#   ro-ota deploy all                  # Отправить прошивки на ПЛК и HMI (HTTP Pull с :8088)
#   ro-ota deploy plc --method upload  # Прямая HTTP-заливка basic.bin в ПЛК
#   ro-ota deploy hmi --method pull    # Обновить только панель оператора HMI
#   ro-ota deploy all --if-idle        # Тихий режим для автомата (пропуск, если плата offline/занята)
#   ro-ota rollback plc                # Откатить прошивку ПЛК на предыдущий слот
# =============================================================================
set -euo pipefail

SRV_ROOT="${RO_SRV_ROOT:-/srv/ro_system}"
OTA_DIR="${SRV_ROOT}/ota"
SECRETS_DIR="${SRV_ROOT}/secrets"
CREDS_ENV="${SECRETS_DIR}/CREDENTIALS.env"

SERVER_IP="192.168.88.250"
OTA_BASE_URL=""
MQTT_HA_USER="homeassistant"
MQTT_HA_PASSWORD=""

if [[ -f "${CREDS_ENV}" && -r "${CREDS_ENV}" ]]; then
    # shellcheck disable=SC1090
    source "${CREDS_ENV}"
fi

SERVER_IP="${SERVER_IP:-$(hostname -I 2>/dev/null | awk '{print $1}')}"
SERVER_IP="${SERVER_IP:-192.168.88.250}"
OTA_BASE_URL="${OTA_BASE_URL:-http://${SERVER_IP}:8088}"

ACTION="${1:-status}"
TARGET="${2:-all}"
shift $(( $# >= 2 ? 2 : ($# >= 1 ? 1 : 0) ))

METHOD="pull"
IF_IDLE=0
PLC_HOST_OVR=""
HMI_HOST_OVR=""
BASIC_AUTH=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        --method)     METHOD="$2"; shift 2 ;;
        --if-idle)    IF_IDLE=1; shift ;;
        --plc-host)   PLC_HOST_OVR="$2"; shift 2 ;;
        --hmi-host)   HMI_HOST_OVR="$2"; shift 2 ;;
        --ota-base)   OTA_BASE_URL="$2"; shift 2 ;;
        --basic-auth) BASIC_AUTH="$2"; shift 2 ;;
        -h|--help)
            sed -n '2,15p' "$0"
            exit 0
            ;;
        *)
            echo "Неизвестный параметр: $1" >&2
            exit 1
            ;;
    esac
done

CURL_AUTH=()
if [[ -n "${BASIC_AUTH}" ]]; then
    CURL_AUTH=(-u "${BASIC_AUTH}")
fi

resolve_board() {
    local explicit="$1"
    local mdns_host="$2"
    local fallback_ip="$3"

    if [[ -n "${explicit}" ]]; then
        if curl -fsS --connect-timeout 2 "${CURL_AUTH[@]}" "http://${explicit}/api/v1/ota/status" >/dev/null 2>&1; then
            echo "${explicit}"
            return 0
        fi
        echo ""
        return 0
    fi
    if curl -fsS --connect-timeout 2 "${CURL_AUTH[@]}" "http://${mdns_host}/api/v1/ota/status" >/dev/null 2>&1; then
        echo "${mdns_host}"
        return 0
    fi
    if curl -fsS --connect-timeout 2 "${CURL_AUTH[@]}" "http://${fallback_ip}/api/v1/ota/status" >/dev/null 2>&1; then
        echo "${fallback_ip}"
        return 0
    fi
    echo ""
}

show_staged_summary() {
    echo "=== Скомпилированные бинарники на сервере (${OTA_DIR}) ==="
    for f in basic.bin ro_hmi.bin; do
        if [[ -s "${OTA_DIR}/${f}" ]]; then
            local sz
            sz="$(du -h "${OTA_DIR}/${f}" | cut -f1)"
            echo "  [+] ${f}: ${sz} (URL: ${OTA_BASE_URL}/${f})"
        else
            echo "  [-] ${f}: ещё не собран"
        fi
    done
    if [[ -f "${OTA_DIR}/versions.json" ]]; then
        jq -r 'to_entries[] | "      \(.key): commit=\(.value.commit_short // .value.tag // "?") branch=\(.value.branch // "-") built=\(.value.staged_at // "-")"' \
            "${OTA_DIR}/versions.json" 2>/dev/null || true
    fi
    echo ""
}

show_board_status() {
    local label="$1"
    local host="$2"
    local mdns="$3"
    local ip="$4"

    local resolved
    resolved="$(resolve_board "${host}" "${mdns}" "${ip}")"
    if [[ -z "${resolved}" ]]; then
        echo "  [${label}] OFFLINE (не отвечает по http://${mdns}/ и http://${ip}/)"
        return 0
    fi

    local st
    st="$(curl -fsS --connect-timeout 3 "${CURL_AUTH[@]}" "http://${resolved}/api/v1/ota/status")"
    echo "  [${label}] ONLINE @ http://${resolved}/"
    echo "${st}" | jq -r '"    версия=\(.version) (\(.build_date // "-")) | слот=\(.partition)->\(.next_partition) | статус=\(.state) | разрешено=\(.allowed // true) \(if (.block_reason // "") != "" then "[\(.block_reason)]" else "" end)"'
}

deploy_one() {
    local label="$1"
    local comp_key="$2"
    local bin_name="$3"
    local host_ovr="$4"
    local mdns="$5"
    local ip="$6"
    local mqtt_topic="$7"

    local bin_path="${OTA_DIR}/${bin_name}"
    if [[ ! -s "${bin_path}" ]]; then
        echo "[${label}] Файл ${bin_path} отсутствует — сначала выполните сборку!" >&2
        return 1
    fi

    local resolved
    resolved="$(resolve_board "${host_ovr}" "${mdns}" "${ip}")"
    if [[ -z "${resolved}" ]]; then
        if [[ "${IF_IDLE}" -eq 1 ]]; then
            echo "[${label}] Плата не в сети (${mdns} / ${ip}) — отложено до включения."
            return 0
        fi
        echo "[${label}] ОШИБКА: плата не найдена по http://${mdns}/ и http://${ip}/" >&2
        return 1
    fi

    local st_json allowed state block_reason cur_ver cur_bdate staged_ver staged_bdate
    st_json="$(curl -fsS --connect-timeout 3 "${CURL_AUTH[@]}" "http://${resolved}/api/v1/ota/status")"
    allowed="$(echo "${st_json}" | jq -r 'if has("allowed") then (.allowed | tostring) else "true" end')"
    state="$(echo "${st_json}" | jq -r '.state // "idle"')"
    block_reason="$(echo "${st_json}" | jq -r '.block_reason // empty')"
    cur_ver="$(echo "${st_json}" | jq -r '.version // "?"')"
    cur_bdate="$(echo "${st_json}" | jq -r '.build_date // ""')"
    staged_ver="$(jq -r --arg k "${comp_key}" '.[$k].app_version // empty' "${OTA_DIR}/versions.json" 2>/dev/null || true)"
    staged_bdate="$(jq -r --arg k "${comp_key}" '.[$k].build_date // empty' "${OTA_DIR}/versions.json" 2>/dev/null || true)"

    if [[ "${state}" != "idle" && "${state}" != "error" ]]; then
        echo "[${label}] OTA уже выполняется (state=${state}) — пропуск."
        return 0
    fi

    if [[ "${IF_IDLE}" -eq 1 && -n "${staged_ver}" && "${cur_ver}" == "${staged_ver}" ]]; then
        if [[ -z "${staged_bdate}" || -z "${cur_bdate}" || "${cur_bdate}" == "${staged_bdate}" ]]; then
            echo "[${label}] На плате уже актуальная прошивка main (${cur_ver}) — обновление не требуется."
            return 0
        fi
    fi

    if [[ "${allowed}" != "true" ]]; then
        echo "[${label}] OTA отложено защитой установки: ${block_reason:-установка в работе}"
        [[ "${IF_IDLE}" -eq 1 ]] && return 0 || return 1
    fi

    local pull_url="${OTA_BASE_URL}/${bin_name}"
    echo "[${label}] Отправка прошивки ${bin_name} на http://${resolved}/ (метод: ${METHOD}, текущая версия: ${cur_ver})..."

    case "${METHOD}" in
        pull)
            local resp
            if resp="$(curl -fsS --connect-timeout 5 "${CURL_AUTH[@]}" \
                -X POST "http://${resolved}/api/v1/ota/pull" \
                -H "Content-Type: application/json" \
                -d "{\"url\":\"${pull_url}\"}" 2>/dev/null)"; then
                echo "  Ответ старта HTTP Pull: ${resp}"
            else
                echo "  HTTP Pull отклонён — автоматический переход на прямую заливку HTTP Upload..."
                resp="$(curl -fsS --connect-timeout 10 --max-time 120 "${CURL_AUTH[@]}" \
                    -X POST "http://${resolved}/api/v1/ota/upload" \
                    -H "Content-Type: application/octet-stream" \
                    --data-binary "@${bin_path}")"
                echo "  Ответ HTTP Upload: ${resp}"
            fi
            ;;
        upload)
            local resp
            resp="$(curl -fsS --connect-timeout 10 --max-time 120 "${CURL_AUTH[@]}" \
                -X POST "http://${resolved}/api/v1/ota/upload" \
                -H "Content-Type: application/octet-stream" \
                --data-binary "@${bin_path}")"
            echo "  Ответ HTTP Upload: ${resp}"
            ;;
        mqtt)
            if [[ -z "${MQTT_HA_PASSWORD}" ]]; then
                echo "[${label}] ОШИБКА: не найден пароль MQTT в ${CREDS_ENV}" >&2
                return 1
            fi
            mosquitto_pub -h 127.0.0.1 -p 1883 \
                -u "${MQTT_HA_USER}" -P "${MQTT_HA_PASSWORD}" \
                -t "${mqtt_topic}" -q 1 \
                -m "{\"url\":\"${pull_url}\"}"
            echo "  Отправлена MQTT-команда в ${mqtt_topic} (${pull_url})"
            ;;
        *)
            echo "Неизвестный метод --method ${METHOD} (допустимы: pull, upload, mqtt)" >&2
            return 1
            ;;
    esac

    echo -n "  Ожидание записи прошивки, перезагрузки и 10с самодиагностики..."
    sleep 4
    for _ in $(seq 1 25); do
        local poll_json p_state p_pending p_ver
        if poll_json="$(curl -fsS --connect-timeout 2 "${CURL_AUTH[@]}" "http://${resolved}/api/v1/ota/status" 2>/dev/null)"; then
            p_state="$(echo "${poll_json}" | jq -r '.state // ""')"
            p_pending="$(echo "${poll_json}" | jq -r '.pending_verify // false')"
            p_ver="$(echo "${poll_json}" | jq -r '.version // "?"')"
            if [[ "${p_state}" == "idle" && "${p_pending}" == "false" ]]; then
                echo " ГОТОВО!"
                echo "  [${label}] Активна прошивка: ${p_ver}, слот: $(echo "${poll_json}" | jq -r '.partition')"
                return 0
            fi
        fi
        echo -n "."
        sleep 2
    done
    echo ""
    echo "  [${label}] Плата перезагружается — проверьте статус через несколько секунд: ro-ota status"
}

rollback_one() {
    local label="$1"
    local host_ovr="$2"
    local mdns="$3"
    local ip="$4"

    local resolved
    resolved="$(resolve_board "${host_ovr}" "${mdns}" "${ip}")"
    if [[ -z "${resolved}" ]]; then
        echo "[${label}] ОШИБКА: плата не в сети (${mdns} / ${ip})" >&2
        return 1
    fi
    echo "[${label}] Запрос отката прошивки на предыдущий OTA-слот (http://${resolved}/)..."
    curl -fsS --connect-timeout 5 "${CURL_AUTH[@]}" -X POST "http://${resolved}/api/v1/ota/rollback"
    echo ""
}

case "${ACTION}" in
    status)
        show_staged_summary
        echo "=== Статус контроллеров в сети ==="
        [[ "${TARGET}" == "all" || "${TARGET}" == "plc" ]] && show_board_status "ПЛК ESP32-S3" "${PLC_HOST_OVR}" "ro-plant.local" "192.168.88.20"
        [[ "${TARGET}" == "all" || "${TARGET}" == "hmi" ]] && show_board_status "Экран ESP32-P4 HMI" "${HMI_HOST_OVR}" "ro-hmi.local" "192.168.88.21"
        ;;
    deploy|push|pull)
        [[ "${ACTION}" == "upload" ]] && METHOD="upload"
        RC=0
        if [[ "${TARGET}" == "all" || "${TARGET}" == "plc" ]]; then
            deploy_one "ПЛК ESP32-S3" "plc_esp32s3" "basic.bin" "${PLC_HOST_OVR}" "ro-plant.local" "192.168.88.20" "ro_plant/command/ota" || RC=$?
        fi
        if [[ "${TARGET}" == "all" || "${TARGET}" == "hmi" ]]; then
            deploy_one "Экран ESP32-P4 HMI" "hmi_esp32p4" "ro_hmi.bin" "${HMI_HOST_OVR}" "ro-hmi.local" "192.168.88.21" "ro_hmi/command/ota" || RC=$?
        fi
        exit "${RC}"
        ;;
    rollback)
        [[ "${TARGET}" == "plc" || "${TARGET}" == "all" ]] && rollback_one "ПЛК ESP32-S3" "${PLC_HOST_OVR}" "ro-plant.local" "192.168.88.20"
        [[ "${TARGET}" == "hmi" || "${TARGET}" == "all" ]] && rollback_one "Экран ESP32-P4 HMI" "${HMI_HOST_OVR}" "ro-hmi.local" "192.168.88.21"
        ;;
    *)
        echo "Использование: ro-ota {status|deploy|rollback} [all|plc|hmi] [--method pull|upload|mqtt] [--if-idle]" >&2
        exit 1
        ;;
esac
