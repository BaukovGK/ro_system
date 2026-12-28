#!/usr/bin/env bash
# =============================================================================
# Автомат обновления программного стека и сборки прошивок RO_system через Git
# Запускается каждые 10 минут через systemd-таймер ro-git-updater.timer (юзер roSystem)
#
# Выполняет:
#   1. Обновление серверного стека Docker Compose, конфигов и RS-485 утилиты
#      из https://github.com/BaukovGK/ro_system.git
#   2. Клонирование / git pull и локальную компиляцию прошивок через ESP-IDF v5.4.4:
#        - BaukovGK/esp32s3_main_controller -> esp32s3 -> /srv/ro_system/ota/basic.bin
#        - BaukovGK/esp32p4_HMI_screen      -> esp32p4 -> /srv/ro_system/ota/ro_hmi.bin
#   3. Валидацию заголовка esp_app_desc_t (magic 0xE9, chip_id, имя проекта, версия)
#      и опциональную безопасную отправку по сети (при AUTO_PUSH_OTA=1, только когда ПЛК idle).
# =============================================================================
set -euo pipefail

SRV_ROOT="${RO_SRV_ROOT:-/srv/ro_system}"
REPO_DIR="${SRV_ROOT}/repo"
SECRETS_DIR="${SRV_ROOT}/secrets"
FIRMWARE_ROOT="${SRV_ROOT}/firmware"
ESP_ACTIVATE="${SRV_ROOT}/esp/activate.sh"
OTA_DIR="${SRV_ROOT}/ota"
VENV_DIR="${SRV_ROOT}/venv"
VERSIONS_JSON="${OTA_DIR}/versions.json"
UPDATER_ENV="${SECRETS_DIR}/updater.env"
LOCK_FILE="/tmp/ro-git-updater.lock"

exec 9>"${LOCK_FILE}"
if ! flock -n 9; then
    echo "[ro-git-updater] Уже выполняется параллельный процесс — пропуск."
    exit 0
fi

if [[ -f "${UPDATER_ENV}" ]]; then
    # shellcheck disable=SC1090
    source "${UPDATER_ENV}"
fi

SERVER_GIT_BRANCH="${SERVER_GIT_BRANCH:-main}"
FIRMWARE_UPDATE_MODE="${FIRMWARE_UPDATE_MODE:-build}"
BUILD_JOBS="${BUILD_JOBS:-4}"
AUTO_PUSH_OTA="${AUTO_PUSH_OTA:-1}"

PLC_GITHUB_REPO="${PLC_GITHUB_REPO:-BaukovGK/esp32s3_main_controller}"
PLC_GIT_BRANCH="${PLC_GIT_BRANCH:-main}"
PLC_IDF_TARGET="${PLC_IDF_TARGET:-esp32s3}"
PLC_TARGET_BIN="${PLC_TARGET_BIN:-basic.bin}"

HMI_GITHUB_REPO="${HMI_GITHUB_REPO:-BaukovGK/esp32p4_HMI_screen}"
HMI_GIT_BRANCH="${HMI_GIT_BRANCH:-main}"
HMI_IDF_TARGET="${HMI_IDF_TARGET:-esp32p4}"
HMI_TARGET_BIN="${HMI_TARGET_BIN:-ro_hmi.bin}"

GITHUB_TOKEN="${GITHUB_TOKEN:-}"

log() {
    echo "[$(date -Is)] $*"
}

# =============================================================================
# ЧАСТЬ 1. Обновление серверного репозитория и утилиты RS-485
# =============================================================================
update_server_repo() {
    if [[ ! -d "${REPO_DIR}/.git" ]]; then
        log "[GIT] Каталог ${REPO_DIR} не является Git-репозиторием — пропуск."
        return 0
    fi

    cd "${REPO_DIR}"
    if ! git remote get-url origin >/dev/null 2>&1; then
        log "[GIT] Remote 'origin' не настроен — пропуск."
        return 0
    fi

    if ! git fetch --quiet origin "${SERVER_GIT_BRANCH}"; then
        log "[GIT][WARN] Не удалось выполнить git fetch origin ${SERVER_GIT_BRANCH}."
        return 0
    fi

    local local_sha remote_sha
    local_sha="$(git rev-parse HEAD)"
    remote_sha="$(git rev-parse "origin/${SERVER_GIT_BRANCH}")"

    if [[ "${local_sha}" == "${remote_sha}" ]]; then
        log "[GIT] Серверный стек и RS-485 утилита актуальны (${local_sha:0:7})."
        return 0
    fi

    local changed
    changed="$(git diff --name-only "${local_sha}" "${remote_sha}")"
    log "[GIT] Обнаружено обновление ${local_sha:0:7} -> ${remote_sha:0:7}. Изменённые файлы:"
    echo "${changed}" | sed 's/^/  - /'

    if ! git merge --ff-only "origin/${SERVER_GIT_BRANCH}"; then
        log "[GIT][ERROR] Не удалось выполнить fast-forward merge в ${REPO_DIR}."
        return 1
    fi

    chmod +x "${REPO_DIR}/scripts/"*.sh "${REPO_DIR}/tools/"*.py 2>/dev/null || true

    if [[ -f "${REPO_DIR}/scripts/deploy_ota.sh" && ! -x /usr/local/bin/ro-ota ]]; then
        sudo -n tee /usr/local/bin/ro-ota >/dev/null <<EOF
#!/usr/bin/env bash
exec "${REPO_DIR}/scripts/deploy_ota.sh" "\$@"
EOF
        sudo -n chmod 0755 /usr/local/bin/ro-ota
    fi

    if ! RO_SECRETS_DIR="${SECRETS_DIR}" docker compose config -q; then
        log "[GIT][ERROR] Ошибка валидации docker-compose.yml! Откат на ${local_sha:0:7}..."
        git reset --hard "${local_sha}"
        return 1
    fi

    if echo "${changed}" | grep -qx "mosquitto/config/acl.conf"; then
        log "[GIT] Обновление Mosquitto ACL (${SRV_ROOT}/mosquitto/auth/acl.conf)..."
        sudo -n install -m 0600 -o 1883 -g 1883 "${REPO_DIR}/mosquitto/config/acl.conf" "${SRV_ROOT}/mosquitto/auth/acl.conf"
    fi

    if echo "${changed}" | grep -qx "udev/99-ro-rs485.rules"; then
        log "[GIT] Обновление udev-правил RS-485..."
        sudo -n install -m 0644 "${REPO_DIR}/udev/99-ro-rs485.rules" /etc/udev/rules.d/99-ro-rs485.rules
        sudo -n udevadm control --reload-rules || true
        sudo -n udevadm trigger || true
    fi

    if echo "${changed}" | grep -q "^tools/requirements\.txt$"; then
        log "[GIT] Обновление Python-зависимостей утилиты RS-485..."
        "${VENV_DIR}/bin/pip" install -q -r "${REPO_DIR}/tools/requirements.txt"
    fi

    if echo "${changed}" | grep -q "^systemd/"; then
        log "[GIT] Обновление systemd-юнитов..."
        sudo -n install -m 0644 "${REPO_DIR}"/systemd/ro-*.service "${REPO_DIR}"/systemd/ro-*.timer /etc/systemd/system/
        sudo -n systemctl daemon-reload
    fi

    if echo "${changed}" | grep -qx "docker-compose.yml"; then
        log "[GIT] Применение изменений Docker Compose..."
        docker compose up -d --remove-orphans
    fi

    if echo "${changed}" | grep -q "^mosquitto/config/"; then
        log "[GIT] Мягкая перезагрузка конфигурации Mosquitto (SIGHUP)..."
        docker kill -s HUP ro_mosquitto >/dev/null 2>&1 || docker compose up -d mosquitto
    fi

    if echo "${changed}" | grep -q "^telegraf/"; then
        log "[GIT] Перезапуск контейнера ro_telegraf..."
        docker compose restart telegraf
    fi

    log "[GIT] Серверный стек успешно обновлён до ${remote_sha:0:7}."
}

# =============================================================================
# ЧАСТЬ 2. Автоматическое клонирование и компиляция прошивок ESP-IDF v5.4.4
# =============================================================================
parse_esp_app_header() {
    local bin_file="$1"
    python3 - "${bin_file}" <<'PY'
import struct, sys
data = open(sys.argv[1], "rb").read(288)
if len(data) < 288 or data[0] != 0xE9:
    sys.exit("bad_magic")
chip_id = struct.unpack_from("<H", data, 12)[0]
app_magic = struct.unpack_from("<I", data, 32)[0]
if app_magic != 0xABCD5432:
    sys.exit("bad_app_desc")
ver = data[48:80].split(b"\x00", 1)[0].decode("utf-8", "replace")
proj = data[80:112].split(b"\x00", 1)[0].decode("utf-8", "replace")
btime = data[112:128].split(b"\x00", 1)[0].decode("utf-8", "replace")
bdate = data[128:144].split(b"\x00", 1)[0].decode("utf-8", "replace")
print(f"0x{chip_id:04x}|{proj}|{ver}|{bdate} {btime}")
PY
}

build_firmware_from_git() {
    local repo_slug="$1"
    local branch="$2"
    local idf_target="$3"
    local comp_key="$4"
    local target_bin="$5"

    if [[ ! -f "${ESP_ACTIVATE}" ]]; then
        log "[IDF][WARN] ESP-IDF ещё не установлен (${ESP_ACTIVATE} не найден) — пропуск сборки ${repo_slug}."
        return 0
    fi

    mkdir -p "${FIRMWARE_ROOT}" "${OTA_DIR}"
    if [[ ! -f "${VERSIONS_JSON}" ]] || ! jq empty "${VERSIONS_JSON}" >/dev/null 2>&1; then
        echo '{}' > "${VERSIONS_JSON}"
    fi

    local repo_url="https://github.com/${repo_slug}.git"
    local src_dir="${FIRMWARE_ROOT}/${repo_slug##*/}"
    local prev_head=""

    if [[ ! -d "${src_dir}/.git" ]]; then
        log "[IDF] Первичное клонирование ${repo_url} (ветка ${branch}) -> ${src_dir}..."
        rm -rf "${src_dir}"
        git clone --branch "${branch}" "${repo_url}" "${src_dir}"
    else
        prev_head="$(git -C "${src_dir}" rev-parse HEAD 2>/dev/null || true)"
        if ! git -C "${src_dir}" fetch --quiet origin "${branch}"; then
            log "[IDF][WARN] Не удалось выполнить git fetch ${repo_slug} (${branch}) — пропуск."
            return 0
        fi
    fi

    local remote_sha staged_sha
    remote_sha="$(git -C "${src_dir}" rev-parse "origin/${branch}")"
    staged_sha="$(jq -r --arg k "${comp_key}" '.[$k].commit // empty' "${VERSIONS_JSON}")"

    if [[ "${remote_sha}" == "${staged_sha}" && -s "${OTA_DIR}/${target_bin}" ]]; then
        log "[IDF] ${repo_slug} (${branch}@${remote_sha:0:7}): бинарник ${target_bin} актуален."
        return 0
    fi

    log "[IDF] Сборка ${repo_slug} (${branch}@${remote_sha:0:7}, target=${idf_target}) -> ${target_bin}..."
    if [[ -n "${prev_head}" && "${prev_head}" != "${remote_sha}" ]] && git -C "${src_dir}" cat-file -e "${prev_head}^{commit}" 2>/dev/null; then
        if git -C "${src_dir}" diff --name-only "${prev_head}" "${remote_sha}" | grep -qE '^(sdkconfig\.defaults|partitions\.csv|dependencies\.lock|idf_component\.yml|main/idf_component\.yml)'; then
            log "[IDF] Изменились параметры конфигурации / зависимости — пересборка sdkconfig и managed_components..."
            rm -rf "${src_dir}/sdkconfig" "${src_dir}/sdkconfig.old" "${src_dir}/managed_components" "${src_dir}/build"
        fi
    fi
    git -C "${src_dir}" checkout -f -B "${branch}" "origin/${branch}"
    git -C "${src_dir}" submodule update --init --recursive

    local build_log="${OTA_DIR}/build_${comp_key}.log"
    (
        set -euo pipefail
        cd "${src_dir}"
        # shellcheck disable=SC1090
        source "${ESP_ACTIVATE}"
        export CMAKE_BUILD_PARALLEL_LEVEL="${BUILD_JOBS}"

        if [[ ! -d build || ! -f sdkconfig ]] || ! grep -q "CONFIG_IDF_TARGET=\"${idf_target}\"" sdkconfig 2>/dev/null; then
            rm -rf build sdkconfig sdkconfig.old
            nice -n 15 idf.py set-target "${idf_target}"
        fi

        nice -n 15 idf.py build
    ) >"${build_log}" 2>&1 || {
        log "[IDF][ERROR] Сборка ${repo_slug} завершилась с ошибкой! Последние строки (${build_log}):"
        tail -n 25 "${build_log}" >&2 || true
        return 1
    }

    local built_bin="${src_dir}/build/${target_bin}"
    if [[ ! -s "${built_bin}" ]]; then
        log "[IDF][ERROR] Не найден выходной файл ${built_bin} после сборки!"
        return 1
    fi

    local hdr_info chip_hex proj_name app_ver build_dt fsize actual_sha
    if ! hdr_info="$(parse_esp_app_header "${built_bin}")"; then
        log "[IDF][ERROR] Некорректный заголовок ESP-IDF у ${built_bin}!"
        return 1
    fi
    IFS='|' read -r chip_hex proj_name app_ver build_dt <<< "${hdr_info}"
    fsize="$(stat -c '%s' "${built_bin}")"
    actual_sha="$(sha256sum "${built_bin}" | awk '{print tolower($1)}')"

    if [[ -f "${OTA_DIR}/${target_bin}" ]]; then
        cp -a "${OTA_DIR}/${target_bin}" "${OTA_DIR}/${target_bin}.prev"
    fi

    local tmp_bin="${OTA_DIR}/.tmp_${target_bin}"
    cp -f "${built_bin}" "${tmp_bin}"
    chmod 0644 "${tmp_bin}"
    mv -f "${tmp_bin}" "${OTA_DIR}/${target_bin}"

    local tmp_ver="${OTA_DIR}/.tmp_versions.json"
    jq --arg k "${comp_key}" \
       --arg repo "${repo_slug}" \
       --arg br "${branch}" \
       --arg sha "${remote_sha}" \
       --arg short "${remote_sha:0:7}" \
       --arg target "${idf_target}" \
       --arg chip "${chip_hex}" \
       --arg proj "${proj_name}" \
       --arg aver "${app_ver}" \
       --arg bdt "${build_dt}" \
       --arg file "${target_bin}" \
       --arg hash "${actual_sha}" \
       --arg ts "$(date -Is)" \
       --argjson sz "${fsize}" \
       '.[$k] = {
           repo: $repo,
           branch: $br,
           commit: $sha,
           commit_short: $short,
           idf_target: $target,
           chip_id: $chip,
           project_name: $proj,
           app_version: $aver,
           build_date: $bdt,
           file: $file,
           sha256: $hash,
           size_bytes: $sz,
           staged_at: $ts
       }' "${VERSIONS_JSON}" > "${tmp_ver}"
    chmod 0644 "${tmp_ver}"
    mv -f "${tmp_ver}" "${VERSIONS_JSON}"

    log "[IDF] ГОТОВО: ${OTA_DIR}/${target_bin} собран (проект=${proj_name}, версия=${app_ver}, сборка='${build_dt}', chip=${chip_hex}, ${fsize} байт)."
}

OVERALL_RC=0
update_server_repo || OVERALL_RC=1

if [[ "${FIRMWARE_UPDATE_MODE}" == "build" ]]; then
    build_firmware_from_git "${PLC_GITHUB_REPO}" "${PLC_GIT_BRANCH}" "${PLC_IDF_TARGET}" "plc_esp32s3" "${PLC_TARGET_BIN}" || OVERALL_RC=1
    build_firmware_from_git "${HMI_GITHUB_REPO}" "${HMI_GIT_BRANCH}" "${HMI_IDF_TARGET}" "hmi_esp32p4" "${HMI_TARGET_BIN}" || OVERALL_RC=1
fi

# Автоматическая доставка собранных прошивок из main на контроллеры в сети
# (выполняется на каждом цикле: если плата была выключена или ПЛК был занят работой насосов,
#  обновление автоматически доставится сразу после выхода установки в IDLE / включения платы)
if [[ "${AUTO_PUSH_OTA}" == "1" && -x "${REPO_DIR}/scripts/deploy_ota.sh" ]]; then
    [[ -s "${OTA_DIR}/${PLC_TARGET_BIN}" ]] && "${REPO_DIR}/scripts/deploy_ota.sh" deploy plc --if-idle || true
    [[ -s "${OTA_DIR}/${HMI_TARGET_BIN}" ]] && "${REPO_DIR}/scripts/deploy_ota.sh" deploy hmi --if-idle || true
fi

exit "${OVERALL_RC}"
