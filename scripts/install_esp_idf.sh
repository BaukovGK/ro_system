#!/usr/bin/env bash
# =============================================================================
# Установка ESP-IDF v5.4.4 LTS (linux-arm64 / x86_64) на сервер Orange Pi 5
# Таргеты: esp32, esp32s3 (Controller), esp32p4 (HMI 10.1") + кэш сборки ccache
# Каталог установки: /srv/ro_system/esp (владелец: roSystem)
# =============================================================================
set -euo pipefail

IDF_VERSION="${IDF_VERSION:-v5.4.4}"
IDF_TARGETS="${IDF_TARGETS:-esp32,esp32s3,esp32p4}"
SRV_ROOT="${RO_SRV_ROOT:-/srv/ro_system}"
ESP_ROOT="${SRV_ROOT}/esp"
export IDF_PATH="${ESP_ROOT}/esp-idf"
export IDF_TOOLS_PATH="${ESP_ROOT}/tools"
CCACHE_ROOT="${ESP_ROOT}/ccache"

SUDO=""
if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    SUDO="sudo"
fi

echo "====================================================================="
echo " [RO_system] Установка ESP-IDF ${IDF_VERSION} (${IDF_TARGETS})"
echo " Каталог: ${ESP_ROOT}"
echo "====================================================================="

echo "[1/4] Установка системных пакетов сборки ESP-IDF..."
$SUDO apt-get update -qq
$SUDO DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    git wget flex bison gperf python3 python3-pip python3-venv \
    cmake ninja-build ccache libffi-dev libssl-dev dfu-util libusb-1.0-0 ca-certificates

mkdir -p "${ESP_ROOT}" "${IDF_TOOLS_PATH}" "${CCACHE_ROOT}" "${SRV_ROOT}/firmware"

echo "[2/4] Клонирование ESP-IDF ${IDF_VERSION} в ${IDF_PATH}..."
if [[ ! -d "${IDF_PATH}/.git" ]]; then
    rm -rf "${IDF_PATH}"
    git clone --branch "${IDF_VERSION}" --depth 1 --recursive --shallow-submodules \
        https://github.com/espressif/esp-idf.git "${IDF_PATH}"
else
    echo "  Репозиторий ${IDF_PATH} уже существует — проверка версии..."
    git -C "${IDF_PATH}" fetch --tags --depth 1 origin "${IDF_VERSION}" || true
    git -C "${IDF_PATH}" checkout -f "${IDF_VERSION}"
    git -C "${IDF_PATH}" submodule update --init --recursive --depth 1
fi

echo "[3/4] Установка тулчейнов (${IDF_TARGETS}) в ${IDF_TOOLS_PATH}..."
"${IDF_PATH}/install.sh" "${IDF_TARGETS}"

echo "[4/4] Создание скрипта активации ${ESP_ROOT}/activate.sh и обёртки /usr/local/bin/ro-idf..."
cat > "${ESP_ROOT}/activate.sh" <<EOF
# Активация среды ESP-IDF ${IDF_VERSION} на Orange Pi 5:
#   source /srv/ro_system/esp/activate.sh
export IDF_PATH="${IDF_PATH}"
export IDF_TOOLS_PATH="${IDF_TOOLS_PATH}"
export IDF_CCACHE_ENABLE=1
export CCACHE_DIR="${CCACHE_ROOT}"
source "\${IDF_PATH}/export.sh" >/dev/null
EOF
chmod 0644 "${ESP_ROOT}/activate.sh"

$SUDO tee /usr/local/bin/ro-idf >/dev/null <<EOF
#!/usr/bin/env bash
set -e
source "${ESP_ROOT}/activate.sh"
exec idf.py "\$@"
EOF
$SUDO chmod 0755 /usr/local/bin/ro-idf

echo ""
echo "Проверка установленной версии ESP-IDF:"
/usr/local/bin/ro-idf --version
echo "ГОТОВО: ESP-IDF ${IDF_VERSION} установлен в ${ESP_ROOT}."
