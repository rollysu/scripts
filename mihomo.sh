#!/usr/bin/env bash
#
# Установка и безопасное обновление mihomo.
#
#   sudo ./install-mihomo.sh                  # установка или обновление до последнего релиза
#   sudo ./install-mihomo.sh --force          # переустановить, даже если версия совпадает
#   sudo ./install-mihomo.sh --version v1.19.2
#   sudo ./install-mihomo.sh --reconfigure    # заново ввести ссылку на подписку
#   sudo ./install-mihomo.sh --no-subscription  # вообще не трогать конфиг и cron
#
# Для запуска без терминала: SUBSCRIPTION_URL='https://...' ./install-mihomo.sh
#
set -euo pipefail

REPO="MetaCubeX/mihomo"
DEFAULT_BIN="/usr/local/bin/mihomo"
DEFAULT_CONFIG_DIR="/etc/mihomo"
SERVICE_NAME="mihomo"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
UPDATER="/usr/local/bin/mihomo-update-config"
UPDATE_LOG="/var/log/mihomo-update.log"
CRON_COMMENT="# mihomo-subscription-update"
CRON_SCHEDULE="0 4 * * *"
USER_AGENT="clash.meta"

MIRRORS=(
    ""
    "https://ghfast.top/"
    "https://gh-proxy.com/"
    "https://ghproxy.net/"
    "https://mirror.ghproxy.com/"
)

CURL_OPTS=(--connect-timeout 8 --max-time 30 --retry 1 --retry-delay 1)
DL_OPTS=(--connect-timeout 8 --max-time 300 --retry 1 --retry-delay 1)

FORCE=0
RECONFIGURE=0
SKIP_SUB=0
WANT_TAG=""

info() { echo "==> $*"; }
warn() { echo "Предупреждение: $*" >&2; }
die()  { echo "Ошибка: $*" >&2; exit 1; }

usage() {
    sed -n '3,12p' "$0" | sed 's/^# \{0,1\}//'
    exit 0
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --force)           FORCE=1 ;;
        --reconfigure)     RECONFIGURE=1 ;;
        --no-subscription) SKIP_SUB=1 ;;
        --version)         shift; WANT_TAG="${1:-}"; [[ -n "${WANT_TAG}" ]] || die "после --version нужен тег" ;;
        -h|--help)         usage ;;
        *)                 die "неизвестный параметр: $1" ;;
    esac
    shift
done

[[ "${EUID}" -eq 0 ]] || die "скрипт нужно запускать от root (используйте sudo)."
command -v systemctl &>/dev/null || die "не найден systemctl, автоматическая установка без systemd невозможна."

# ---------------------------------------------------------------- пакеты ---
PKG_MANAGER=""
for pm in apt-get dnf yum pacman zypper apk; do
    if command -v "${pm}" &>/dev/null; then PKG_MANAGER="${pm}"; break; fi
done

pkg_name_for() {
    if [[ "$1" == "crontab" ]]; then
        case "${PKG_MANAGER}" in
            apt-get) echo "cron" ;;
            *)       echo "cronie" ;;
        esac
    else
        echo "$1"
    fi
}

install_pkg() {
    local pkg="$1"
    info "Устанавливаю пакет '${pkg}' (${PKG_MANAGER})..."
    case "${PKG_MANAGER}" in
        apt-get) apt-get update -qq; DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkg}" ;;
        dnf)     dnf install -y "${pkg}" ;;
        yum)     yum install -y "${pkg}" ;;
        pacman)  pacman -Sy --noconfirm "${pkg}" ;;
        zypper)  zypper install -y "${pkg}" ;;
        apk)     apk add --no-cache "${pkg}" ;;
        *)       die "не удалось определить пакетный менеджер, установите '${pkg}' вручную." ;;
    esac
}

for cmd in curl gzip install crontab; do
    if ! command -v "${cmd}" &>/dev/null; then
        install_pkg "$(pkg_name_for "${cmd}")"
        command -v "${cmd}" &>/dev/null || die "не удалось установить '${cmd}', установите вручную."
    fi
done

for svc in cron crond cronie; do
    if systemctl list-unit-files "${svc}.service" 2>/dev/null | grep -q "${svc}.service"; then
        systemctl enable --now "${svc}" &>/dev/null || true
        break
    fi
done

# ------------------------------------------- поиск существующей установки ---
BIN_PATH=""
CONFIG_DIR="${DEFAULT_CONFIG_DIR}"
SERVICE_EXISTS=0
WAS_ACTIVE=0

if systemctl cat "${SERVICE_NAME}" &>/dev/null; then
    SERVICE_EXISTS=1
    EXEC_LINE="$(systemctl cat "${SERVICE_NAME}" 2>/dev/null | grep -m1 '^ExecStart=' || true)"
    p="$(echo "${EXEC_LINE}" | sed -E 's/^ExecStart=[-@+!:]*//' | awk '{print $1}')"
    if [[ -n "${p}" && -x "${p}" ]]; then BIN_PATH="${p}"; fi
    d="$(echo "${EXEC_LINE}" | grep -oE -- '-d[ =]+[^ ]+' | head -n1 | sed -E 's/^-d[ =]+//' || true)"
    if [[ -n "${d}" ]]; then CONFIG_DIR="${d}"; fi
    if systemctl is-active --quiet "${SERVICE_NAME}"; then WAS_ACTIVE=1; fi
fi

if [[ -z "${BIN_PATH}" ]]; then
    BIN_PATH="$(command -v mihomo 2>/dev/null || true)"
fi

IS_UPDATE=0
if [[ -n "${BIN_PATH}" ]]; then
    IS_UPDATE=1
else
    BIN_PATH="${DEFAULT_BIN}"
fi

CONFIG_FILE="${CONFIG_DIR}/config.yaml"
CURLRC="${CONFIG_DIR}/subscription.curlrc"

INSTALLED_VER=""
if (( IS_UPDATE )); then
    INSTALLED_VER="$("${BIN_PATH}" -v 2>/dev/null | grep -oE 'v[0-9]+(\.[0-9]+){2}[^ ]*' | head -n1 || true)"
    info "Найдена установка: ${BIN_PATH} (${INSTALLED_VER:-версия не определена}), конфиг: ${CONFIG_DIR}"
else
    info "Существующая установка не найдена, ставлю в ${BIN_PATH}"
fi

# ----------------------------------------------------------- архитектура ---
ARCH_RAW="$(uname -m)"
case "${ARCH_RAW}" in
    x86_64|amd64)  ARCH="amd64" ;;
    aarch64|arm64) ARCH="arm64" ;;
    armv7l|armv7)  ARCH="armv7" ;;
    armv6l)        ARCH="armv6" ;;
    i386|i686)     ARCH="386" ;;
    *) die "неподдерживаемая архитектура '${ARCH_RAW}'." ;;
esac
info "Архитектура: ${ARCH_RAW} -> ${ARCH}"

LEVELS=("")
if [[ "${ARCH}" == "amd64" ]]; then
    has_flag() { grep -qw "$1" /proc/cpuinfo 2>/dev/null; }
    if has_flag avx2 && has_flag bmi1 && has_flag bmi2 && has_flag fma && has_flag movbe; then
        LEVELS=("v3" "v2" "v1")
    elif has_flag sse4_2 && has_flag popcnt; then
        LEVELS=("v2" "v1")
    else
        LEVELS=("v1")
    fi
    info "Уровень микроархитектуры CPU: x86-64-${LEVELS[0]}"
fi

# -------------------------------------------------------- работа с сетью ---
WORKING_MIRROR=""

# download URL OUT_FILE MIN_SIZE [опции curl...]
download() {
    local url="$1" out="$2" min="$3" mirror code size
    shift 3
    local -a opts=("$@")
    local -a try_mirrors=("${MIRRORS[@]}")
    if [[ -n "${WORKING_MIRROR}" ]]; then try_mirrors=("${WORKING_MIRROR}" "${MIRRORS[@]}"); fi

    for mirror in "${try_mirrors[@]}"; do
        code="$(curl -sSL "${opts[@]}" -w '%{http_code}' -o "${out}" "${mirror}${url}" 2>/dev/null || echo 000)"
        size="$(stat -c%s "${out}" 2>/dev/null || echo 0)"
        if [[ "${code}" == "200" && "${size}" -ge "${min}" ]]; then
            WORKING_MIRROR="${mirror}"
            return 0
        fi
    done
    return 1
}

get_latest_tag() {
    local tmp tag url
    tmp="$(mktemp)"

    # 1) GitHub API
    if download "https://api.github.com/repos/${REPO}/releases/latest" "${tmp}" 1 \
            "${CURL_OPTS[@]}" -H "Accept: application/vnd.github+json" \
        && grep -q '"tag_name"' "${tmp}"; then
        tag="$(sed -nE 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' "${tmp}" | head -n1)"
        if [[ -n "${tag}" ]]; then rm -f "${tmp}"; echo "${tag}"; return 0; fi
    fi
    rm -f "${tmp}"

    # 2) запасной вариант: редирект github.com/.../releases/latest -> .../tag/<tag>
    local mirror
    for mirror in "${MIRRORS[@]}"; do
        url="$(curl -sSLI "${CURL_OPTS[@]}" -o /dev/null -w '%{url_effective}' \
            "${mirror}https://github.com/${REPO}/releases/latest" 2>/dev/null || true)"
        tag="${url##*/}"
        if [[ "${tag}" =~ ^v[0-9]+\.[0-9]+ ]]; then echo "${tag}"; return 0; fi
    done
    return 1
}

# ---------------------------------------------------------- версия релиза ---
if [[ -n "${WANT_TAG}" ]]; then
    TAG_NAME="${WANT_TAG}"
else
    info "Запрашиваю последний релиз ${REPO}..."
    TAG_NAME="$(get_latest_tag)" || die "не удалось определить последний релиз (GitHub недоступен или блокируется). Можно указать версию вручную: --version vX.Y.Z"
fi
info "Целевая версия: ${TAG_NAME}"

UPDATE_BINARY=1
if (( IS_UPDATE )) && [[ "${INSTALLED_VER}" == "${TAG_NAME}" ]] && (( ! FORCE )); then
    info "Уже установлена версия ${TAG_NAME}, бинарник не трогаю (для переустановки: --force)."
    UPDATE_BINARY=0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

# ------------------------------------------------------ обновление ядра ---
if (( UPDATE_BINARY )); then
    TMP_GZ="${TMP_DIR}/mihomo.gz"
    TMP_BIN="${TMP_DIR}/mihomo"

    downloaded=0
    for level in "${LEVELS[@]}"; do
        if [[ -n "${level}" ]]; then
            asset="mihomo-linux-${ARCH}-${level}-${TAG_NAME}.gz"
        else
            asset="mihomo-linux-${ARCH}-${TAG_NAME}.gz"
        fi
        url="https://github.com/${REPO}/releases/download/${TAG_NAME}/${asset}"
        info "Скачиваю ${asset}..."
        if download "${url}" "${TMP_GZ}" 1000000 "${DL_OPTS[@]}" && gzip -t "${TMP_GZ}" 2>/dev/null; then
            downloaded=1
            break
        fi
        warn "не удалось скачать ${asset}"
    done
    (( downloaded )) || die "не удалось скачать бинарник ни напрямую, ни через зеркала. Проверьте https://github.com/${REPO}/releases"

    gzip -d -c "${TMP_GZ}" > "${TMP_BIN}"
    chmod 755 "${TMP_BIN}"
    NEW_VER_OUT="$("${TMP_BIN}" -v 2>&1)" || die "скачанный бинарник не запускается на этой системе: ${NEW_VER_OUT}"
    info "Скачано: $(echo "${NEW_VER_OUT}" | head -n1)"

    # новое ядро должно принимать текущий конфиг, иначе не трогаем рабочую установку
    if (( IS_UPDATE )) && [[ -s "${CONFIG_FILE}" ]]; then
        if ! CHECK_OUT="$("${TMP_BIN}" -t -d "${CONFIG_DIR}" 2>&1)"; then
            echo "${CHECK_OUT}" | tail -n 8 >&2
            if (( FORCE )); then
                warn "новое ядро не приняло текущий конфиг, но указан --force, продолжаю."
            else
                die "новое ядро не принимает текущий конфиг. Обновление отменено, всё осталось как было (игнорировать проверку: --force)."
            fi
        else
            info "Текущий конфиг проходит проверку новым ядром."
        fi
    fi

    BACKUP_BIN=""
    if [[ -f "${BIN_PATH}" ]]; then
        BACKUP_BIN="${BIN_PATH}.bak"
        cp -p "${BIN_PATH}" "${BACKUP_BIN}"
        info "Резервная копия старого ядра: ${BACKUP_BIN}"
    fi

    mkdir -p "$(dirname "${BIN_PATH}")"
    install -m 755 "${TMP_BIN}" "${BIN_PATH}.new"
    mv -f "${BIN_PATH}.new" "${BIN_PATH}"
    info "Ядро установлено в ${BIN_PATH}"

    if (( WAS_ACTIVE )); then
        info "Перезапускаю сервис..."
        systemctl restart "${SERVICE_NAME}" || true
        sleep 5
        if ! systemctl is-active --quiet "${SERVICE_NAME}"; then
            warn "сервис не поднялся с новым ядром, откатываюсь."
            journalctl -u "${SERVICE_NAME}" -n 15 --no-pager >&2 || true
            if [[ -n "${BACKUP_BIN}" && -f "${BACKUP_BIN}" ]]; then
                mv -f "${BACKUP_BIN}" "${BIN_PATH}"
                systemctl restart "${SERVICE_NAME}" || true
                die "выполнен откат на прежнее ядро."
            fi
            die "бэкапа нет, откат невозможен."
        fi
        info "Сервис работает на новом ядре."
    fi
fi

mkdir -p "${CONFIG_DIR}"

# ------------------------------------- скрипт обновления подписки (cron) ---
{
    echo '#!/usr/bin/env bash'
    printf 'BIN=%q\nCONFIG_DIR=%q\nSERVICE=%q\nUA=%q\n' \
        "${BIN_PATH}" "${CONFIG_DIR}" "${SERVICE_NAME}" "${USER_AGENT}"
    cat <<'EOF'
set -euo pipefail

CONFIG_FILE="${CONFIG_DIR}/config.yaml"
CURLRC="${CONFIG_DIR}/subscription.curlrc"

[[ -s "${CURLRC}" ]] || { echo "Нет ${CURLRC}, подписка не настроена." >&2; exit 1; }

if command -v flock &>/dev/null; then
    exec 9>/var/lock/mihomo-update.lock
    flock -n 9 || { echo "Обновление уже выполняется."; exit 0; }
fi

TMP="$(mktemp)"
trap 'rm -f "${TMP}"' EXIT

echo "[$(date '+%F %T')] Загружаю подписку..."
if ! curl -fsSL -A "${UA}" --connect-timeout 15 --max-time 60 --retry 2 --retry-delay 2 \
        -K "${CURLRC}" -o "${TMP}"; then
    echo "Не удалось скачать подписку, конфиг не изменён." >&2
    exit 1
fi

[[ -s "${TMP}" ]] || { echo "Подписка вернула пустой ответ, конфиг не изменён." >&2; exit 1; }

if ! OUT="$("${BIN}" -t -d "${CONFIG_DIR}" -f "${TMP}" 2>&1)"; then
    echo "Скачанный конфиг не прошёл проверку, оставляю прежний:" >&2
    echo "${OUT}" | tail -n 8 >&2
    exit 1
fi

if [[ -f "${CONFIG_FILE}" ]] && cmp -s "${TMP}" "${CONFIG_FILE}"; then
    echo "Конфиг не изменился, перезапуск не нужен."
    exit 0
fi

if [[ -f "${CONFIG_FILE}" ]]; then
    cp -p "${CONFIG_FILE}" "${CONFIG_FILE}.bak"
fi
install -m 600 "${TMP}" "${CONFIG_FILE}"
echo "Конфиг обновлён."

[[ "${NO_RESTART:-0}" == "1" ]] && exit 0

if systemctl is-active --quiet "${SERVICE}"; then
    systemctl restart "${SERVICE}" || true
    sleep 5
    if ! systemctl is-active --quiet "${SERVICE}"; then
        echo "Сервис не поднялся с новым конфигом, возвращаю прежний." >&2
        if [[ -f "${CONFIG_FILE}.bak" ]]; then
            cp -p "${CONFIG_FILE}.bak" "${CONFIG_FILE}"
            systemctl restart "${SERVICE}" || true
        fi
        exit 1
    fi
    echo "Сервис перезапущен."
fi
EOF
} > "${UPDATER}"
chmod 755 "${UPDATER}"

# ------------------------------------------------------------ systemd-юнит ---
UNIT_CREATED=0
if (( SERVICE_EXISTS )); then
    info "systemd-юнит уже существует, не перезаписываю (${SERVICE_FILE})."
else
    info "Создаю systemd-юнит ${SERVICE_FILE}..."
    cat > "${SERVICE_FILE}" <<EOF
[Unit]
Description=mihomo daemon
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${BIN_PATH} -d ${CONFIG_DIR}
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE CAP_SYS_TIME CAP_SYS_PTRACE CAP_DAC_READ_SEARCH CAP_DAC_OVERRIDE
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE CAP_SYS_TIME CAP_SYS_PTRACE CAP_DAC_READ_SEARCH CAP_DAC_OVERRIDE

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "${SERVICE_NAME}" &>/dev/null
    UNIT_CREATED=1
fi

# --------------------------------------------------------------- подписка ---
SUB_URL="${SUBSCRIPTION_URL:-}"
HAVE_SUB=0
[[ -s "${CURLRC}" ]] && HAVE_SUB=1
NEED_URL=0

if (( SKIP_SUB )); then
    info "Настройка подписки пропущена (--no-subscription)."
elif (( RECONFIGURE )); then
    NEED_URL=1
elif (( HAVE_SUB )); then
    info "Подписка уже настроена, конфиг не трогаю."
elif [[ -s "${CONFIG_FILE}" ]]; then
    if [[ -n "${SUB_URL}" ]]; then
        NEED_URL=1
    elif [[ -t 0 ]]; then
        echo "Найден существующий конфиг ${CONFIG_FILE}, автообновление по подписке не настроено."
        read -r -p "Настроить автообновление? Конфиг будет заменён (с бэкапом .bak) [y/N]: " ans
        if [[ "${ans}" =~ ^[YyДд] ]]; then NEED_URL=1; fi
    else
        info "Конфиг уже есть, подписка не настроена. Оставляю как есть."
    fi
else
    NEED_URL=1
fi

if (( NEED_URL )); then
    if [[ -z "${SUB_URL}" ]]; then
        if [[ -t 0 ]]; then
            while [[ -z "${SUB_URL}" ]]; do
                read -r -p "Введите ссылку на подписку (URL конфига): " SUB_URL
            done
        else
            warn "ссылка на подписку не задана (переменная SUBSCRIPTION_URL), пропускаю."
        fi
    fi

    if [[ -n "${SUB_URL}" ]]; then
        if [[ "${SUB_URL}" == *'"'* || "${SUB_URL}" == *$'\n'* || "${SUB_URL}" == *'\'* ]]; then
            die "ссылка содержит недопустимые символы (кавычки, обратный слэш или перенос строки)."
        fi
        ( umask 077; printf 'url = "%s"\n' "${SUB_URL}" > "${CURLRC}" )
        chmod 600 "${CURLRC}"
        HAVE_SUB=1
        info "Скачиваю и проверяю конфиг по подписке..."
        if NO_RESTART=1 "${UPDATER}"; then
            :
        else
            warn "не удалось применить конфиг по подписке. Cron попробует позже, прежний конфиг (если был) не тронут."
        fi
    fi
fi

# ------------------------------------------------ запуск после установки ---
if (( UNIT_CREATED )); then
    if [[ -s "${CONFIG_FILE}" ]]; then
        systemctl restart "${SERVICE_NAME}" || warn "mihomo не запустился, смотрите: journalctl -u ${SERVICE_NAME} -e"
    else
        warn "конфига ${CONFIG_FILE} нет, сервис не запускаю. Положите конфиг и выполните: systemctl start ${SERVICE_NAME}"
    fi
elif (( ! WAS_ACTIVE )) && (( NEED_URL )) && [[ -s "${CONFIG_FILE}" ]]; then
    systemctl restart "${SERVICE_NAME}" || warn "mihomo не запустился, смотрите: journalctl -u ${SERVICE_NAME} -e"
elif (( WAS_ACTIVE )) && (( NEED_URL )) && (( ! UPDATE_BINARY )); then
    systemctl restart "${SERVICE_NAME}" || warn "mihomo не перезапустился, смотрите: journalctl -u ${SERVICE_NAME} -e"
fi

# ------------------------------------------------------------------- cron ---
if (( HAVE_SUB )); then
    CRON_LINE="${CRON_SCHEDULE} ${UPDATER} >> ${UPDATE_LOG} 2>&1 ${CRON_COMMENT}"
    info "Настраиваю cron-задачу обновления подписки..."
    if { { crontab -l 2>/dev/null || true; } | grep -vF "${CRON_COMMENT}" || true; echo "${CRON_LINE}"; } | crontab -; then
        info "Cron-задача установлена (старая запись с этим комментарием заменена)."
    else
        warn "не удалось прописать crontab. Добавьте вручную через 'crontab -e':"
        echo "  ${CRON_LINE}" >&2
    fi
fi

FINAL_VER="$("${BIN_PATH}" -v 2>/dev/null | head -n1 || true)"
echo
echo "==================================================="
echo " Готово!"
echo " Ядро:    ${BIN_PATH}"
echo " Версия:  ${FINAL_VER:-${TAG_NAME}}"
echo " Конфиг:  ${CONFIG_FILE}"
if (( HAVE_SUB )); then
echo " Подписка обновляется ежедневно (${CRON_SCHEDULE}), перезапуск только при изменении конфига"
echo "   вручную: ${UPDATER}   лог: ${UPDATE_LOG}"
fi
if [[ -f "${BIN_PATH}.bak" ]]; then
echo " Откат ядра: mv ${BIN_PATH}.bak ${BIN_PATH} && systemctl restart ${SERVICE_NAME}"
fi
echo " Статус:  systemctl status ${SERVICE_NAME}"
echo "==================================================="
