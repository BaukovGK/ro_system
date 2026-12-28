#!/usr/bin/env bash
# =============================================================================
# Автомат обновления программного стека RO_system через Git и GitHub Releases
# Запускается каждые 10 минут через systemd-таймер ro-git-updater.timer (юзер roSystem)
#
# Обновляет:
#   1. Серверный стек Docker Compose, конфиги, скрипты, udev и утилиту RS-485
#      из Git-репозитория https://github.com/BaukovGK/ro_system.git
#   2. Бинарные OTA-прошивки ПЛК ESP32-S3 (basic.bin) и панели HMI ESP32-P4 (ro_hmi.bin)
#      из GitHub Releases в /srv/ro_system/ota/ (БЕЗ автоматической перезагрузки плат!)
# =============================================================================
set -euo pipefail

SRV_ROOT="${RO_SRV_ROOT:-/srv/ro_system}"
REPO_DIR="${SRV_ROOT}/repo"
SECRETS_DIR="${SRV_ROOT}/secrets"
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
PLC_GITHUB_REPO="${PLC_GITHUB_REPO:-BaukovGK/esp32s3_main_controller}"
PLC_TARGET_BIN="${PLC_TARGET_BIN:-basic.bin}"
HMI_GITHUB_REPO="${HMI_GITHUB_REPO:-BaukovGK/esp32p4_HMI_screen}"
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
        log "[GIT][WARN] Не удалось выполнить git fetch origin ${SERVER_GIT_BRANCH} (нет сети?)."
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
        log "[GIT][ERROR] Не удалось выполнить fast-forward merge! Проверьте локальные изменения в ${REPO_DIR}."
        return 1
    fi

    chmod +x "${REPO_DIR}/scripts/"*.sh "${REPO_DIR}/tools/"*.py 2>/dev/null || true

    # Валидация docker-compose.yml перед применением изменений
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
# ЧАСТЬ 2. Безопасная загрузка OTA-прошивок ESP32 из GitHub Releases
# (только скачивание и проверка SHA-256 + magic byte 0xE9, без ребута плат!)
# =============================================================================
sync_github_release_ota() {
    local repo_slug="$1"
    local comp_key="$2"
    local target_bin="$3"

    mkdir -p "${OTA_DIR}"
    if [[ ! -f "${VERSIONS_JSON}" ]] || ! jq empty "${VERSIONS_JSON}" >/dev/null 2>&1; then
        echo '{}' > "${VERSIONS_JSON}"
    fi

    local -a auth_args=()
    if [[ -n "${GITHUB_TOKEN}" ]]; then
        auth_args=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
    fi

    local tmp_api="/tmp/ro_gh_release_${comp_key}.json"
    local http_code
    http_code="$(curl -sS -L --connect-timeout 8 --max-time 25 \
        -H "Accept: application/vnd.github+json" \
        -H "X-GitHub-Api-Version: 2022-11-28" \
        "${auth_args[@]}" \
        -o "${tmp_api}" -w "%{http_code}" \
        "https://api.github.com/repos/${repo_slug}/releases/latest" || echo "000")"

    if [[ "${http_code}" == "404" ]]; then
        log "[OTA] ${repo_slug}: опубликованных GitHub Releases пока нет — пропуск."
        rm -f "${tmp_api}"
        return 0
    fi

    if [[ "${http_code}" != "200" ]]; then
        log "[OTA][WARN] ${repo_slug}: GitHub API вернул HTTP ${http_code} — пропуск."
        rm -f "${tmp_api}"
        return 0
    fi

    local tag asset_json
    tag="$(jq -r '.tag_name // empty' "${tmp_api}")"
    asset_json="$(jq -c --arg t "${target_bin}" '
        ([.assets[] | select(.name == $t)] | first) //
        (if ([.assets[] | select(.name | endswith(".bin"))] | length) == 1
         then ([.assets[] | select(.name | endswith(".bin"))] | first)
         else null end)
    ' "${tmp_api}")"

    if [[ -z "${tag}" || "${asset_json}" == "null" || -z "${asset_json}" ]]; then
        log "[OTA] ${repo_slug} (${tag:-no-tag}): бинарный ассет ${target_bin} в релизе не найден — пропуск."
        rm -f "${tmp_api}"
        return 0
    fi

    local asset_id asset_name asset_url asset_digest sha_asset_url cur_id
    asset_id="$(echo "${asset_json}" | jq -r '.id')"
    asset_name="$(echo "${asset_json}" | jq -r '.name')"
    asset_url="$(echo "${asset_json}" | jq -r '.browser_download_url')"
    asset_digest="$(echo "${asset_json}" | jq -r '.digest // empty')"
    sha_asset_url="$(jq -r --arg n "${asset_name}.sha256" '.assets[] | select(.name == $n) | .browser_download_url' "${tmp_api}" | head -n 1)"
    rm -f "${tmp_api}"

    cur_id="$(jq -r --arg k "${comp_key}" '.[$k].asset_id // empty' "${VERSIONS_JSON}")"
    if [[ "${cur_id}" == "${asset_id}" && -s "${OTA_DIR}/${target_bin}" ]]; then
        log "[OTA] ${repo_slug}: прошивка ${target_bin} актуальна (${tag}, asset_id=${asset_id})."
        return 0
    fi

    log "[OTA] ${repo_slug}: скачивание нового релиза ${tag} (${asset_name} -> ${target_bin})..."
    local tmp_bin="${OTA_DIR}/.tmp_${target_bin}"
    rm -f "${tmp_bin}"

    if ! curl -fsSL --connect-timeout 10 --max-time 180 "${auth_args[@]}" -o "${tmp_bin}" "${asset_url}"; then
        log "[OTA][ERROR] Ошибка скачивания ${asset_url}"
        rm -f "${tmp_bin}"
        return 1
    fi

    local fsize magic actual_sha expected_sha=""
    fsize="$(stat -c '%s' "${tmp_bin}")"
    if [[ "${fsize}" -lt 65536 ]]; then
        log "[OTA][ERROR] Файл ${asset_name} слишком мал (${fsize} байт < 64 КБ) — отклонён!"
        rm -f "${tmp_bin}"
        return 1
    fi

    magic="$(od -An -tx1 -N1 "${tmp_bin}" | tr -d ' \n')"
    if [[ "${magic}" != "e9" ]]; then
        log "[OTA][ERROR] Некорректный заголовок образа ESP32 (magic=0x${magic}, ожидался 0xe9) — отклонён!"
        rm -f "${tmp_bin}"
        return 1
    fi

    actual_sha="$(sha256sum "${tmp_bin}" | awk '{print tolower($1)}')"
    if [[ "${asset_digest}" == sha256:* ]]; then
        expected_sha="$(echo "${asset_digest#sha256:}" | tr '[:upper:]' '[:lower:]')"
    elif [[ -n "${sha_asset_url}" ]]; then
        expected_sha="$(curl -fsSL --connect-timeout 8 --max-time 20 "${auth_args[@]}" "${sha_asset_url}" | awk 'NR==1{print tolower($1)}' || true)"
    fi

    if [[ -n "${expected_sha}" && "${actual_sha}" != "${expected_sha}" ]]; then
        log "[OTA][ERROR] Несовпадение SHA-256 для ${asset_name}! Ожидался ${expected_sha}, получен ${actual_sha}."
        rm -f "${tmp_bin}"
        return 1
    fi

    if [[ -f "${OTA_DIR}/${target_bin}" ]]; then
        cp -a "${OTA_DIR}/${target_bin}" "${OTA_DIR}/${target_bin}.prev"
    fi

    chmod 0644 "${tmp_bin}"
    mv -f "${tmp_bin}" "${OTA_DIR}/${target_bin}"

    local tmp_ver="${OTA_DIR}/.tmp_versions.json"
    jq --arg k "${comp_key}" \
       --arg repo "${repo_slug}" \
       --arg tag "${tag}" \
       --arg aid "${asset_id}" \
       --arg aname "${asset_name}" \
       --arg file "${target_bin}" \
       --arg sha "${actual_sha}" \
       --arg ts "$(date -Is)" \
       --argjson sz "${fsize}" \
       '.[$k] = {repo: $repo, tag: $tag, asset_id: $aid, source_asset: $aname, file: $file, sha256: $sha, size_bytes: $sz, staged_at: $ts}' \
       "${VERSIONS_JSON}" > "${tmp_ver}"
    chmod 0644 "${tmp_ver}"
    mv -f "${tmp_ver}" "${VERSIONS_JSON}"

    log "[OTA] Готово: ${OTA_DIR}/${target_bin} обновлён до ${tag} (SHA256=${actual_sha:0:12}..., ${fsize} байт). Автоперезагрузка плат отключена."
}

update_server_repo
sync_github_release_ota "${PLC_GITHUB_REPO}" "plc_esp32s3" "${PLC_TARGET_BIN}"
sync_github_release_ota "${HMI_GITHUB_REPO}" "hmi_esp32p4" "${HMI_TARGET_BIN}"
