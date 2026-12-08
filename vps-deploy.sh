#!/usr/bin/env bash
# ==============================================================================
# vps-deploy.sh - VPS 伪装站 (Nginx + acme.sh) + Docker + 3x-ui 一键部署与管理脚本
# 支持系统: Ubuntu / Debian (systemd + apt)
# ==============================================================================

set -u
set -o pipefail

# ----------------------------- 全局常量与默认配置 -----------------------------
readonly SCRIPT_VERSION="1.2.4"
readonly CONFIG_DIR="/etc/vps-deploy"
readonly CONFIG_FILE="${CONFIG_DIR}/config.env"
readonly CERT_HISTORY_FILE="${CONFIG_DIR}/cert-history.log"
readonly LOG_FILE="/var/log/vps-deploy.log"
readonly INSTALL_BIN="/usr/local/bin/vps-deploy"
readonly SHORT_BIN="/usr/local/bin/vps"
readonly SCRIPT_RAW_URL="https://raw.githubusercontent.com/jason-vr3/vps-web-3xui-deploy/main/vps-deploy.sh"
readonly CERT_RELOAD_HOOK="/usr/local/bin/vps-cert-reload.sh"
readonly ACME_HOME="/root/.acme.sh"
readonly ACME_BIN="${ACME_HOME}/acme.sh"
readonly CERT_BASE_DIR="/root/cert"
readonly WEB_BASE_DIR="/var/www"
readonly XUI_BIN="/usr/local/x-ui/x-ui"
readonly XUI_INSTALL_URL="https://raw.githubusercontent.com/mhsanaei/3x-ui/master/install.sh"

# 运行时标志
SHORT_CMD_READY="false"
_ACTIVE_PROBE_FILE=""

# 可持久化配置变量
DOMAIN=""
EMAIL=""
FALLBACK_PORT="8443"
ENABLE_DOCKER="true"
IPV6_ENABLED="false"

# 运行时系统信息
OS_ID=""
OS_CODENAME=""
OS_PRETTY=""
DOCKER_DISTRO=""
SYS_ARCH=""
PUBLIC_IPV4=""
PUBLIC_IPV6=""

# 颜色定义
if [[ -t 1 ]]; then
    readonly C_RESET='\033[0m'
    readonly C_BOLD='\033[1m'
    readonly C_DIM='\033[2m'
    readonly C_RED='\033[0;31m'
    readonly C_GREEN='\033[0;32m'
    readonly C_YELLOW='\033[0;33m'
    readonly C_BLUE='\033[0;34m'
    readonly C_CYAN='\033[0;36m'
    readonly C_WHITE='\033[1;37m'
else
    readonly C_RESET=''
    readonly C_BOLD=''
    readonly C_DIM=''
    readonly C_RED=''
    readonly C_GREEN=''
    readonly C_YELLOW=''
    readonly C_BLUE=''
    readonly C_CYAN=''
    readonly C_WHITE=''
fi

# ----------------------------- 日志与终端输出 -----------------------------
ensure_log_file() {
    mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
    touch "$LOG_FILE" 2>/dev/null || true
}

_write_log() {
    local level="$1"
    shift
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    printf '[%s] [%s] %s\n' "$ts" "$level" "$*" >>"$LOG_FILE" 2>/dev/null || true
}

log_info() {
    printf "${C_CYAN}[INFO]${C_RESET} %s\n" "$*"
    _write_log "INFO" "$*"
}

log_ok() {
    printf "${C_GREEN}[ OK ]${C_RESET} %s\n" "$*"
    _write_log "OK" "$*"
}

log_warn() {
    printf "${C_YELLOW}[WARN]${C_RESET} %s\n" "$*"
    _write_log "WARN" "$*"
}

log_err() {
    printf "${C_RED}[ERR ]${C_RESET} %s\n" "$*" >&2
    _write_log "ERR" "$*"
}

log_step() {
    printf "\n${C_BOLD}${C_BLUE}>>> %s${C_RESET}\n" "$*"
    _write_log "STEP" "$*"
}

hr_line() {
    printf "${C_DIM}────────────────────────────────────────────────────────────────────────${C_RESET}\n"
}

_read_tty_line() {
    local __rvar="$1"
    local __rline=""
    local __rrc=0
    if [[ -t 0 ]]; then
        read -r __rline || __rrc=$?
    elif (exec 3</dev/tty) 2>/dev/null; then
        read -r __rline </dev/tty || __rrc=$?
    else
        read -r __rline || __rrc=$?
    fi
    printf -v "$__rvar" '%s' "$__rline"
    return "$__rrc"
}

pause_enter() {
    local msg="${1:-按回车键继续...}"
    printf "\n${C_DIM}%s${C_RESET}" "$msg"
    local _dummy=""
    _read_tty_line _dummy || true
}

prompt_yes_no() {
    local prompt="$1"
    local default="${2:-Y}"
    local hint="[Y/n]"
    [[ "${default^^}" == "N" ]] && hint="[y/N]"

    local ans=""
    local rc=0
    while true; do
        printf "${C_WHITE}%s %s: ${C_RESET}" "$prompt" "$hint"
        rc=0
        _read_tty_line ans || rc=$?
        # Ctrl+C (128+2) 或 Ctrl+D (EOF) 立即中止，绝不死循环
        if [[ "$rc" -ne 0 ]]; then
            printf "\n"
            return 1
        fi
        ans="${ans:-$default}"
        case "${ans^^}" in
            Y|YES) return 0 ;;
            N|NO|Q|0) return 1 ;;
            *) printf "${C_YELLOW}请输入 y 或 n（或 q 取消）。${C_RESET}\n" ;;
        esac
    done
}

# 无子 shell 直接读入目标变量，确保 Ctrl+C (SIGINT) 与 Ctrl+D (EOF) 立即响应
prompt_input() {
    local __target_var="$1"
    local __prompt="$2"
    local __default="${3:-}"
    local __out=""
    local __rc=0
    if [[ -n "$__default" ]]; then
        printf "${C_WHITE}%s [默认: %s]: ${C_RESET}" "$__prompt" "$__default" >&2
    else
        printf "${C_WHITE}%s: ${C_RESET}" "$__prompt" >&2
    fi
    _read_tty_line __out || __rc=$?
    if [[ "$__rc" -ne 0 ]]; then
        printf "\n" >&2
        printf -v "$__target_var" '%s' ""
        return "$__rc"
    fi
    __out="${__out:-$__default}"
    printf -v "$__target_var" '%s' "$__out"
    return 0
}

is_cancel_input() {
    local v="${1:-}"
    v="$(printf '%s' "$v" | tr -d '[:space:]')"
    case "${v,,}" in
        0|q|quit|exit|back|cancel) return 0 ;;
        *) return 1 ;;
    esac
}

# ----------------------------- 配置持久化 -----------------------------
load_config() {
    if [[ -f "$CONFIG_FILE" ]]; then
        # shellcheck disable=SC1090
        source "$CONFIG_FILE" 2>/dev/null || true
    fi
    FALLBACK_PORT="${FALLBACK_PORT:-8443}"
    ENABLE_DOCKER="${ENABLE_DOCKER:-true}"
    IPV6_ENABLED="${IPV6_ENABLED:-false}"
}

save_config() {
    mkdir -p "$CONFIG_DIR"
    chmod 700 "$CONFIG_DIR"
    cat >"$CONFIG_FILE" <<EOF
# vps-deploy.sh 配置文件（自动维护）
DOMAIN="${DOMAIN}"
EMAIL="${EMAIL}"
FALLBACK_PORT="${FALLBACK_PORT}"
ENABLE_DOCKER="${ENABLE_DOCKER}"
IPV6_ENABLED="${IPV6_ENABLED}"
EOF
    chmod 600 "$CONFIG_FILE"
}

# ----------------------------- 基础环境检测与自安装 -----------------------------
require_root() {
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        log_err "请使用 root 权限运行本脚本（例如: sudo bash $0）。"
        exit 1
    fi
}

detect_os() {
    if [[ ! -r /etc/os-release ]]; then
        log_err "无法读取 /etc/os-release，暂不支持当前系统。"
        exit 1
    fi

    # shellcheck disable=SC1091
    source /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_CODENAME="${VERSION_CODENAME:-${UBUNTU_CODENAME:-}}"
    OS_PRETTY="${PRETTY_NAME:-$OS_ID}"
    SYS_ARCH="$(dpkg --print-architecture 2>/dev/null || uname -m)"

    case "$OS_ID" in
        ubuntu)
            DOCKER_DISTRO="ubuntu"
            ;;
        debian)
            DOCKER_DISTRO="debian"
            ;;
        *)
            if [[ "${ID_LIKE:-}" == *ubuntu* ]]; then
                DOCKER_DISTRO="ubuntu"
                log_warn "检测到衍生系统 (${OS_PRETTY})，将按 Ubuntu 兼容方式处理。"
            elif [[ "${ID_LIKE:-}" == *debian* ]]; then
                DOCKER_DISTRO="debian"
                log_warn "检测到衍生系统 (${OS_PRETTY})，将按 Debian 兼容方式处理。"
            else
                log_err "当前系统 (${OS_PRETTY}) 不是 Debian/Ubuntu，本脚本依赖 apt 与 Debian 系 Nginx 目录结构。"
                exit 1
            fi
            ;;
    esac

    if [[ -z "$OS_CODENAME" ]] && command -v lsb_release >/dev/null 2>&1; then
        OS_CODENAME="$(lsb_release -cs 2>/dev/null || true)"
    fi

    if ! command -v systemctl >/dev/null 2>&1; then
        log_err "未检测到 systemd (systemctl)，不支持无 systemd 的容器/精简环境。"
        exit 1
    fi
}

detect_ipv6() {
    if ip -6 addr show scope global 2>/dev/null | grep -q 'inet6'; then
        IPV6_ENABLED="true"
    else
        IPV6_ENABLED="false"
    fi
}

_cleanup_on_exit() {
    if [[ -n "${_ACTIVE_PROBE_FILE:-}" && -f "$_ACTIVE_PROBE_FILE" ]]; then
        rm -f "$_ACTIVE_PROBE_FILE" 2>/dev/null || true
    fi
}

_on_interrupt() {
    printf "\n${C_YELLOW}[中断] 已取消操作并安全退出。${C_RESET}\n" >&2
    exit 130
}

trap _cleanup_on_exit EXIT
trap _on_interrupt INT
trap 'exit 143' TERM

self_install_command() {
    local src=""
    src="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || true)"
    local freshly_installed="false"

    if [[ -n "$src" && -f "$src" && "$src" != /dev/fd/* && "$src" != /proc/self/fd/* ]]; then
        if [[ "$src" != "$INSTALL_BIN" ]]; then
            if [[ ! -f "$INSTALL_BIN" ]] || ! cmp -s "$src" "$INSTALL_BIN" 2>/dev/null; then
                if cp -f "$src" "$INSTALL_BIN" 2>/dev/null && chmod 755 "$INSTALL_BIN" 2>/dev/null; then
                    _write_log "INFO" "Synced global command to ${INSTALL_BIN}"
                    freshly_installed="true"
                fi
            fi
        fi
    elif [[ ! -x "$INSTALL_BIN" ]] && command -v curl >/dev/null 2>&1; then
        # 支持 bash <(curl -fsSL ...) 运行方式自动落地为全局命令
        if curl -fsSL --max-time 20 "$SCRIPT_RAW_URL" -o "$INSTALL_BIN" 2>/dev/null && chmod 755 "$INSTALL_BIN" 2>/dev/null; then
            _write_log "INFO" "Installed global command from ${SCRIPT_RAW_URL}"
            freshly_installed="true"
        fi
    fi

    # 仅在主命令存在时注册短命令 /usr/local/bin/vps -> /usr/local/bin/vps-deploy
    if [[ -x "$INSTALL_BIN" ]]; then
        if [[ -L "$SHORT_BIN" && "$(readlink -f "$SHORT_BIN" 2>/dev/null || true)" == "$INSTALL_BIN" ]]; then
            SHORT_CMD_READY="true"
        elif [[ ! -e "$SHORT_BIN" && ! -L "$SHORT_BIN" ]]; then
            # 检查 PATH 中是否已有其他同名 vps 命令，避免静默遮蔽系统原有工具
            local existing_vps=""
            existing_vps="$(command -v vps 2>/dev/null || true)"
            if [[ -z "$existing_vps" || "$existing_vps" == "$SHORT_BIN" ]]; then
                if ln -sf "$INSTALL_BIN" "$SHORT_BIN" 2>/dev/null; then
                    SHORT_CMD_READY="true"
                    _write_log "INFO" "Created short command symlink ${SHORT_BIN} -> ${INSTALL_BIN}"
                    freshly_installed="true"
                fi
            else
                log_warn "检测到系统已存在其他 'vps' 命令 (${existing_vps})，为避免冲突未覆盖；请使用 'vps-deploy' 唤起面板。"
            fi
        else
            log_warn "检测到 ${SHORT_BIN} 已被非本脚本占用，未覆盖；请使用 'vps-deploy' 唤起面板。"
        fi
    fi

    if [[ "$freshly_installed" == "true" ]]; then
        if [[ "$SHORT_CMD_READY" == "true" ]]; then
            log_ok "已自动注册全局快捷命令：以后在任意目录直接输入 'vps'（或 'vps-deploy'）即可唤起本管理面板！"
        else
            log_ok "已自动注册全局命令：以后在任意目录直接输入 'vps-deploy' 即可唤起本管理面板！"
        fi
    fi
}

print_shortcut_banner() {
    printf "\n${C_BOLD}${C_GREEN}┌────────────────────────────────────────────────────────────────────┐${C_RESET}\n"
    printf "${C_BOLD}${C_GREEN}│                    日常运维快捷呼出命令已就绪                      │${C_RESET}\n"
    printf "${C_BOLD}${C_GREEN}├────────────────────────────────────────────────────────────────────┤${C_RESET}\n"
    if [[ "$SHORT_CMD_READY" == "true" ]]; then
        printf "  打开管理面板 : ${C_CYAN}vps${C_RESET}          （或 ${C_CYAN}vps-deploy${C_RESET}）\n"
        printf "  查看状态看板 : ${C_CYAN}vps status${C_RESET}   |  深度体检 : ${C_CYAN}vps check${C_RESET}\n"
        printf "  查看对接参数 : ${C_CYAN}vps info${C_RESET}     |  改域名   : ${C_CYAN}vps domain <新域名>${C_RESET}\n"
        printf "  修改回落端口 : ${C_CYAN}vps port${C_RESET}     |  软件体检 : ${C_CYAN}vps audit${C_RESET}\n"
    else
        printf "  打开管理面板 : ${C_CYAN}vps-deploy${C_RESET}\n"
        printf "  查看状态看板 : ${C_CYAN}vps-deploy status${C_RESET}   |  查看对接参数 : ${C_CYAN}vps-deploy info${C_RESET}\n"
    fi
    if xui_is_installed; then
        printf "  进入 3x-ui   : ${C_CYAN}x-ui${C_RESET}         （直接打开 3x-ui 原生管理菜单）\n"
    else
        printf "  进入 3x-ui   : ${C_DIM}安装 3x-ui 后在终端输入 x-ui 即可打开原生菜单${C_RESET}\n"
    fi
    printf "${C_BOLD}${C_GREEN}└────────────────────────────────────────────────────────────────────┘${C_RESET}\n"
}

# ----------------------------- APT / DPKG 锁检测与容错 -----------------------------
_find_apt_lock_holders() {
    local lock_files=(
        "/var/lib/dpkg/lock-frontend"
        "/var/lib/dpkg/lock"
        "/var/lib/apt/lists/lock"
        "/var/cache/apt/archives/lock"
    )
    local pids=""
    local f=""
    for f in "${lock_files[@]}"; do
        [[ -e "$f" ]] || continue
        if command -v fuser >/dev/null 2>&1; then
            local p
            p="$(fuser "$f" 2>/dev/null || true)"
            [[ -n "$p" ]] && pids+=" ${p}"
        elif command -v lsof >/dev/null 2>&1; then
            local p
            p="$(lsof -t "$f" 2>/dev/null || true)"
            [[ -n "$p" ]] && pids+=" ${p}"
        fi
    done

    # 兜底通过进程名检测（括号确保精确匹配每个分支）
    local proc_pids
    proc_pids="$(pgrep -x '(apt|apt-get|dpkg|unattended-upgr)' 2>/dev/null || true)"
    [[ -n "$proc_pids" ]] && pids+=" ${proc_pids}"

    # 去重
    if [[ -n "${pids// /}" ]]; then
        printf '%s\n' $pids | sort -u | tr '\n' ' ' | sed 's/[[:space:]]*$//'
    fi
}

_describe_pids() {
    local pids="$1"
    local p=""
    for p in $pids; do
        if [[ -d "/proc/${p}" ]]; then
            local cmd
            cmd="$(ps -p "$p" -o pid=,comm=,args= 2>/dev/null | sed 's/^[[:space:]]*//' || true)"
            [[ -n "$cmd" ]] && printf "    PID %s\n" "$cmd"
        fi
    done
}

wait_for_apt_lock() {
    local max_wait=120
    local interval=5
    local waited=0

    while true; do
        local holders
        holders="$(_find_apt_lock_holders)"
        if [[ -z "$holders" ]]; then
            # 额外检查 dpkg 是否处于上次中断后的脏状态
            if dpkg --audit 2>/dev/null | grep -q .; then
                log_warn "检测到 dpkg 存在未完成的事务，正在自动尝试修复 (dpkg --configure -a)..."
                DEBIAN_FRONTEND=noninteractive dpkg --configure -a >>"$LOG_FILE" 2>&1 || {
                    log_err "dpkg 自动修复失败，请查看日志: ${LOG_FILE}"
                    return 1
                }
                log_ok "dpkg 状态已修复。"
            fi
            return 0
        fi

        if [[ "$waited" -eq 0 ]]; then
            log_warn "检测到系统正在执行 APT/DPKG 更新，当前锁被以下进程占用："
            _describe_pids "$holders"
            log_info "将自动等待锁释放（最长 ${max_wait} 秒，每 ${interval} 秒检测一次）..."
        fi

        if [[ "$waited" -ge "$max_wait" ]]; then
            printf "\n"
            log_warn "已等待 ${max_wait} 秒，APT/DPKG 仍被占用："
            _describe_pids "$holders"
            printf "\n请选择处理方式：\n"
            printf "  1) 继续再等待 %s 秒（推荐，最安全）\n" "$max_wait"
            printf "  2) 停止后台自动更新服务 (apt-daily / unattended-upgrades) 并重试\n"
            printf "  3) 中止当前操作，手动排查\n"
            local choice=""
            prompt_input choice "请输入选项" "1" || return 1
            case "$choice" in
                1)
                    waited=0
                    continue
                    ;;
                2)
                    log_info "正在安全停止后台自动更新定时器与服务..."
                    systemctl stop apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true
                    systemctl stop apt-daily.service apt-daily-upgrade.service unattended-upgrades.service 2>/dev/null || true
                    sleep 3
                    waited=0
                    continue
                    ;;
                *)
                    log_err "用户取消操作。请稍等系统更新完成后再重试。"
                    return 1
                    ;;
            esac
        fi

        printf "\r${C_YELLOW}[WAIT]${C_RESET} 等待 APT 锁释放中... (%ds / %ds)   " "$waited" "$max_wait"
        sleep "$interval"
        waited=$((waited + interval))
    done
}

apt_safe_update() {
    wait_for_apt_lock || return 1
    log_info "正在更新 APT 软件源索引..."
    if DEBIAN_FRONTEND=noninteractive apt-get update -y >>"$LOG_FILE" 2>&1; then
        log_ok "APT 源索引更新完成。"
        return 0
    else
        log_err "apt-get update 执行失败，最近日志如下："
        tail -n 15 "$LOG_FILE"
        return 1
    fi
}

apt_safe_install() {
    wait_for_apt_lock || return 1
    log_info "正在安装软件包: $*"
    if DEBIAN_FRONTEND=noninteractive apt-get install -y "$@" >>"$LOG_FILE" 2>&1; then
        log_ok "安装完成: $*"
        return 0
    else
        log_err "安装失败: $*，最近日志如下："
        tail -n 20 "$LOG_FILE"
        return 1
    fi
}

apt_safe_remove() {
    wait_for_apt_lock || return 1
    log_info "正在移除软件包: $*"
    DEBIAN_FRONTEND=noninteractive apt-get remove -y "$@" >>"$LOG_FILE" 2>&1 || true
}

# 仅筛选本机实际已安装或残留配置的包后再 purge，避免单个不存在的包名导致整条 apt-get purge 中断失败
apt_safe_purge_installed() {
    local targets=()
    local pkg=""
    for pkg in "$@"; do
        local st=""
        st="$(dpkg-query -W -f='${Status}\n' "$pkg" 2>/dev/null || true)"
        if [[ "$st" == *installed* || "$st" == *config-files* ]]; then
            targets+=("$pkg")
        fi
    done

    if [[ "${#targets[@]}" -eq 0 ]]; then
        log_info "未检测到需要通过 APT 卸载的目标软件包。"
        return 0
    fi

    wait_for_apt_lock || return 1
    log_info "正在彻底卸载软件包: ${targets[*]}"
    if DEBIAN_FRONTEND=noninteractive apt-get purge -y "${targets[@]}" >>"$LOG_FILE" 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get autoremove -y >>"$LOG_FILE" 2>&1 || true
        return 0
    else
        log_warn "apt-get purge 执行出现告警，尝试继续清理并记录日志: ${LOG_FILE}"
        tail -n 15 "$LOG_FILE"
        return 1
    fi
}

# ----------------------------- 端口检测与冲突处理 -----------------------------
# 输出格式: 每行 "listen_addr|proc_name|pid"（兼容 mawk 与 gawk）
get_port_listeners() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -tlnp 2>/dev/null | awk -v p=":${port}" '
            NR>1 {
                addr=$4
                n=length(p)
                if (length(addr) >= n && substr(addr, length(addr)-n+1) == p) {
                    proc="unknown"; pid="?"
                    if (match($0, /"[^"]+",pid=[0-9]+/)) {
                        s=substr($0, RSTART, RLENGTH)
                        sub(/^"/, "", s)
                        idx=index(s, "\",pid=")
                        if (idx > 0) {
                            proc=substr(s, 1, idx-1)
                            pid=substr(s, idx+6)
                        }
                    }
                    print addr "|" proc "|" pid
                }
            }
        ' | sort -u
    elif command -v netstat >/dev/null 2>&1; then
        netstat -tlnp 2>/dev/null | awk -v p=":${port}" '
            NR>2 {
                addr=$4
                n=length(p)
                if (length(addr) >= n && substr(addr, length(addr)-n+1) == p) {
                    split($7, a, "/")
                    pid=(a[1] ? a[1] : "?")
                    proc=(a[2] ? a[2] : "unknown")
                    print addr "|" proc "|" pid
                }
            }
        ' | sort -u
    fi
}

# 输出简洁描述（给面板看板用）
port_summary() {
    local port="$1"
    local info
    info="$(get_port_listeners "$port")"
    if [[ -z "$info" ]]; then
        printf "空闲"
    else
        printf '%s\n' "$info" | awk -F'|' '{print $2 "(" $1 ")"}' | paste -sd ',' -
    fi
}

find_next_free_port() {
    local candidate="$1"
    local tries=0
    while [[ "$tries" -lt 200 ]]; do
        if [[ -z "$(get_port_listeners "$candidate")" ]]; then
            printf '%s' "$candidate"
            return 0
        fi
        candidate=$((candidate + 1))
        tries=$((tries + 1))
    done
    printf '18443'
}

_guess_systemd_unit_from_pid() {
    local pid="$1"
    local unit=""
    if [[ -r "/proc/${pid}/cgroup" ]]; then
        unit="$(grep -oE '[^/]+\.service' "/proc/${pid}/cgroup" 2>/dev/null | head -n 1 || true)"
    fi
    printf '%s' "$unit"
}

check_and_resolve_port_80() {
    local listeners
    listeners="$(get_port_listeners 80)"
    [[ -z "$listeners" ]] && return 0

    # 检查是否存在非 nginx 进程占用 80
    local conflict_lines=""
    local line=""
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        local proc="${line#*|}"
        proc="${proc%%|*}"
        if [[ "$proc" != "nginx" ]]; then
            conflict_lines+="${line}"$'\n'
        fi
    done <<<"$listeners"

    if [[ -z "$conflict_lines" ]]; then
        log_ok "80 端口当前由 nginx 占用（正常）。"
        return 0
    fi

    log_warn "检测到 80 端口被非 Nginx 进程占用（会导致 Nginx 无法监听及证书签发失败）："
    while IFS='|' read -r addr proc pid; do
        [[ -z "$addr" ]] && continue
        local unit
        unit="$(_guess_systemd_unit_from_pid "$pid")"
        printf "    地址: %-20s 进程: %-14s PID: %-8s 服务: %s\n" "$addr" "$proc" "$pid" "${unit:-未知}"
    done <<<"$conflict_lines"

    printf "\n请选择处理方式：\n"
    printf "  1) 自动停止并禁用占用 80 端口的冲突服务/进程（推荐）\n"
    printf "  2) 忽略冲突继续执行（风险：Nginx 可能启动失败）\n"
    printf "  3) 中止安装，手动排查\n"
    local choice=""
    prompt_input choice "请输入选项" "1" || return 1
    case "$choice" in
        1)
            while IFS='|' read -r addr proc pid; do
                [[ -z "$pid" || "$pid" == "?" ]] && continue
                local unit
                unit="$(_guess_systemd_unit_from_pid "$pid")"
                if [[ -n "$unit" ]]; then
                    log_info "正在停止并禁用服务 ${unit}..."
                    systemctl stop "$unit" 2>/dev/null || true
                    systemctl disable "$unit" 2>/dev/null || true
                else
                    log_info "正在终止进程 ${proc} (PID: ${pid})..."
                    kill "$pid" 2>/dev/null || true
                    sleep 1
                    kill -0 "$pid" 2>/dev/null && kill -9 "$pid" 2>/dev/null || true
                fi
            done <<<"$conflict_lines"
            sleep 1
            if [[ -n "$(get_port_listeners 80 | grep -v '|nginx|' || true)" ]]; then
                log_err "80 端口仍有冲突进程未能释放，请手动排查后重试。"
                return 1
            fi
            log_ok "80 端口冲突已清除。"
            return 0
            ;;
        2)
            log_warn "已选择忽略 80 端口冲突并继续。"
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

check_and_resolve_fallback_port() {
    while true; do
        local listeners
        listeners="$(get_port_listeners "$FALLBACK_PORT")"
        if [[ -z "$listeners" ]]; then
            log_ok "本地回落端口 ${FALLBACK_PORT} 空闲可用。"
            return 0
        fi

        # 如果仅是当前 nginx 自己监听了 127.0.0.1:FALLBACK_PORT，则视为幂等重跑，直接放行
        local non_nginx=""
        non_nginx="$(printf '%s\n' "$listeners" | grep -v '|nginx|' || true)"
        if [[ -z "$non_nginx" ]]; then
            log_ok "本地回落端口 ${FALLBACK_PORT} 当前由 nginx 监听（已有配置）。"
            return 0
        fi

        log_warn "本地回落端口 ${FALLBACK_PORT} 已被其他进程占用："
        while IFS='|' read -r addr proc pid; do
            [[ -z "$addr" ]] && continue
            printf "    地址: %-20s 进程: %-14s PID: %s\n" "$addr" "$proc" "$pid"
        done <<<"$non_nginx"

        local suggested
        suggested="$(find_next_free_port "$((FALLBACK_PORT + 1))")"
        printf "\n请选择处理方式：\n"
        printf "  1) 自动切换为空闲端口 %s（推荐）\n" "$suggested"
        printf "  2) 手动输入其他回落端口\n"
        printf "  3) 中止操作\n"
        local choice=""
        prompt_input choice "请输入选项" "1" || return 1
        case "$choice" in
            1)
                FALLBACK_PORT="$suggested"
                save_config
                log_ok "已切换本地回落端口为: ${FALLBACK_PORT}"
                return 0
                ;;
            2)
                local custom=""
                prompt_input custom "请输入新的本地回落端口 (1024-65535，输入 0 或 q 取消)" "$suggested" || return 1
                is_cancel_input "$custom" && return 1
                if [[ "$custom" =~ ^[0-9]+$ ]] && (( custom >= 1024 && custom <= 65535 )) && [[ "$custom" != "80" && "$custom" != "443" ]]; then
                    FALLBACK_PORT="$custom"
                    save_config
                else
                    log_warn "端口无效，请输入 1024-65535 之间且非 80/443 的端口。"
                fi
                ;;
            *)
                return 1
                ;;
        esac
    done
}

check_port_443_advisory() {
    local listeners
    listeners="$(get_port_listeners 443)"
    if [[ -z "$listeners" ]]; then
        log_ok "443 端口当前空闲，可直接供 3x-ui / Xray 使用。"
        return 0
    fi
    if printf '%s\n' "$listeners" | grep -qiE 'xray|x-ui'; then
        log_ok "443 端口当前由 Xray / 3x-ui 占用（符合预期架构）。"
        return 0
    fi
    log_warn "注意: 443 端口当前已被占用 ($(port_summary 443))。"
    log_warn "若计划让 3x-ui / Xray 监听 443 并回落到 127.0.0.1:${FALLBACK_PORT}，请确保先释放 443。"
}

get_ssh_ports() {
    local ports=""
    if command -v ss >/dev/null 2>&1; then
        ports="$(ss -tlnp 2>/dev/null | awk '/"sshd"/ {
            addr=$4
            sub(/^.*:/, "", addr)
            if (addr ~ /^[0-9]+$/) print addr
        }' | sort -nu | paste -sd ',' - || true)"
    fi
    if [[ -z "$ports" && -r /etc/ssh/sshd_config ]]; then
        ports="$(awk '/^[[:space:]]*Port[[:space:]]+[0-9]+/ {print $2}' /etc/ssh/sshd_config 2>/dev/null | sort -nu | paste -sd ',' - || true)"
    fi
    printf '%s' "${ports:-22}"
}

is_ssh_port() {
    local p="$1"
    local ssh_ports
    ssh_ports="$(get_ssh_ports)"
    [[ ",${ssh_ports}," == *",${p},"* ]]
}

get_xui_panel_port() {
    local out=""
    if [[ -x "$XUI_BIN" ]]; then
        out="$("$XUI_BIN" setting -show 2>/dev/null || true)"
    elif command -v x-ui >/dev/null 2>&1; then
        out="$(x-ui setting -show 2>/dev/null || true)"
    fi
    if [[ -n "$out" ]]; then
        printf '%s\n' "$out" | sed -nE 's/.*port:[[:space:]]*([0-9]+).*/\1/Ip' | head -n 1
    fi
}

is_valid_custom_port() {
    local p="$1"
    [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1024 && p <= 65535 )) && [[ "$p" != "80" && "$p" != "443" ]]
}

show_ports_overview() {
    load_config
    local ssh_p xui_p
    ssh_p="$(get_ssh_ports)"
    xui_p="$(get_xui_panel_port || true)"

    printf "\n${C_BOLD}${C_CYAN}====================== VPS 关键端口全景总览 ======================${C_RESET}\n"
    printf "  %-18s : %-10s | 监听状态: %s\n" "SSH 远程端口" "$ssh_p" "系统远程登录（禁止占用）"
    printf "  %-18s : %-10s | 监听状态: %s\n" "HTTP 验证端口" "80" "$(port_summary 80)  [Let's Encrypt HTTP-01 固定要求]"
    printf "  %-18s : %-10s | 监听状态: %s\n" "HTTPS 入口端口" "443" "$(port_summary 443)  [留给 3x-ui / Xray]"
    printf "  %-18s : %-10s | 监听状态: %s\n" "Nginx 回落端口" "${FALLBACK_PORT}" "$(port_summary "$FALLBACK_PORT")  [仅本地 127.0.0.1]"
    if xui_is_installed; then
        printf "  %-18s : %-10s | 监听状态: %s\n" "3x-ui 面板端口" "${xui_p:-未读取}" "$([[ -n "$xui_p" ]] && port_summary "$xui_p" || printf '请用 x-ui 查看')"
    else
        printf "  %-18s : %-10s | 监听状态: %s\n" "3x-ui 面板端口" "未安装" "-"
    fi
    printf "${C_BOLD}${C_CYAN}==================================================================${C_RESET}\n"
}

# ----------------------------- 域名、DNS 与防火墙预检 -----------------------------
sanitize_domain() {
    local raw="$1"
    # 去空白、去协议、去路径、去端口、去末尾点、转小写
    raw="$(printf '%s' "$raw" | tr -d '[:space:]' | sed -E 's#^https?://##I; s#/.*$##; s#:[0-9]+$##; s#\.$##')"
    printf '%s' "${raw,,}"
}

validate_domain_format() {
    local d="$1"
    [[ -z "$d" ]] && return 1
    [[ ${#d} -gt 253 ]] && return 1
    # 不允许纯 IPv4
    if [[ "$d" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        return 1
    fi
    # 至少包含一个点，且每个标签符合 RFC 1035/1123
    if [[ "$d" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]]; then
        return 0
    fi
    return 1
}

_http_get_text() {
    local ip_ver="$1" # -4 or -6
    local url="$2"
    if command -v curl >/dev/null 2>&1; then
        curl "$ip_ver" -fsS --max-time 5 "$url" 2>/dev/null | tr -d '[:space:]' || true
    elif command -v wget >/dev/null 2>&1; then
        wget "$ip_ver" -qO- --timeout=5 "$url" 2>/dev/null | tr -d '[:space:]' || true
    fi
}

fetch_public_ips() {
    PUBLIC_IPV4=""
    PUBLIC_IPV6=""
    local url=""
    for url in "https://api.ipify.org" "https://ipv4.icanhazip.com" "https://ifconfig.me/ip"; do
        PUBLIC_IPV4="$(_http_get_text -4 "$url")"
        [[ "$PUBLIC_IPV4" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && break
        PUBLIC_IPV4=""
    done
    if [[ "$IPV6_ENABLED" == "true" ]]; then
        for url in "https://api64.ipify.org" "https://ipv6.icanhazip.com"; do
            PUBLIC_IPV6="$(_http_get_text -6 "$url")"
            [[ "$PUBLIC_IPV6" == *:* ]] && break
            PUBLIC_IPV6=""
        done
    fi
}

resolve_domain_a() {
    local d="$1"
    if command -v dig >/dev/null 2>&1; then
        dig +short A "$d" 2>/dev/null | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' | sort -u
    else
        getent ahostsv4 "$d" 2>/dev/null | awk '{print $1}' | grep -E '^([0-9]{1,3}\.){3}[0-9]{1,3}$' | sort -u
    fi
}

resolve_domain_aaaa() {
    local d="$1"
    if command -v dig >/dev/null 2>&1; then
        dig +short AAAA "$d" 2>/dev/null | grep ':' | sort -u
    else
        getent ahostsv6 "$d" 2>/dev/null | awk '{print $1}' | grep ':' | sort -u
    fi
}

check_domain_dns_interactive() {
    local d="$1"
    while true; do
        log_info "正在探测本机公网 IP 与域名 ${d} 的 DNS 解析..."
        fetch_public_ips
        local dns_a dns_aaaa
        dns_a="$(resolve_domain_a "$d" || true)"
        dns_aaaa="$(resolve_domain_aaaa "$d" || true)"

        printf "    本机公网 IPv4 : %s\n" "${PUBLIC_IPV4:-未获取到}"
        [[ -n "$PUBLIC_IPV6" ]] && printf "    本机公网 IPv6 : %s\n" "$PUBLIC_IPV6"
        printf "    域名 A 记录   : %s\n" "${dns_a:-无}"
        [[ -n "$dns_aaaa" ]] && printf "    域名 AAAA 记录: %s\n" "$dns_aaaa"

        local matched="false"
        if [[ -n "$PUBLIC_IPV4" && -n "$dns_a" ]] && printf '%s\n' "$dns_a" | grep -Fxq "$PUBLIC_IPV4"; then
            matched="true"
        fi
        if [[ -n "$PUBLIC_IPV6" && -n "$dns_aaaa" ]] && printf '%s\n' "$dns_aaaa" | grep -Fxq "$PUBLIC_IPV6"; then
            matched="true"
        fi

        # 特殊提醒：域名存在 AAAA 记录，但本机无 IPv6
        if [[ -n "$dns_aaaa" && "$IPV6_ENABLED" != "true" ]]; then
            log_warn "域名存在 AAAA (IPv6) 记录，但当前 VPS 未启用公网 IPv6！Let's Encrypt 优先走 IPv6 验证，极易失败。"
            log_warn "建议到域名解析商处删除该域名的 AAAA 记录后再签发证书。"
        fi

        if [[ "$matched" == "true" ]]; then
            log_ok "域名 DNS 解析已正确指向本机！"
            return 0
        fi

        if [[ -z "$dns_a" && -z "$dns_aaaa" ]]; then
            log_warn "域名 ${d} 尚未解析到任何 IP（可能刚添加记录尚未生效）。"
        else
            log_warn "域名 ${d} 解析的 IP 与本机公网 IP 不一致！"
            log_warn "常见原因：① A 记录写错；② 开启了 Cloudflare 橙云代理（CDN）；③ 本地 DNS 缓存未刷新。"
        fi

        printf "\n请选择处理方式：\n"
        printf "  1) 重新检测 DNS（等待解析生效后重试）\n"
        printf "  2) 更换其他域名\n"
        printf "  3) 我确认已配置正确（例如反代/CDN场景），强行继续\n"
        printf "  4) 中止安装\n"
        local choice=""
        prompt_input choice "请输入选项" "1" || return 1
        case "$choice" in
            1) continue ;;
            2) return 2 ;; # 调用方重新输入域名
            3)
                log_warn "用户选择跳过 DNS 匹配检查并继续。"
                return 0
                ;;
            *) return 1 ;;
        esac
    done
}

check_ufw_firewall() {
    if ! command -v ufw >/dev/null 2>&1; then
        log_info "未安装 UFW 防火墙（若使用云厂商安全组，请确保外部已放行 TCP 80 / 443）。"
        return 0
    fi

    local ufw_out
    ufw_out="$(ufw status 2>/dev/null || true)"
    if ! printf '%s\n' "$ufw_out" | grep -qi "Status: active"; then
        log_info "UFW 防火墙当前未启用（若使用云厂商安全组，请确保外部已放行 TCP 80 / 443）。"
        return 0
    fi

    local need_80="false"
    local need_443="false"
    if ! printf '%s\n' "$ufw_out" | grep -qE '(^|\s)(80(/tcp)?|Nginx HTTP|Nginx Full|WWW|WWW Full)\s+ALLOW'; then
        need_80="true"
    fi
    if ! printf '%s\n' "$ufw_out" | grep -qE '(^|\s)(443(/tcp)?|Nginx HTTPS|Nginx Full|WWW Secure|WWW Full)\s+ALLOW'; then
        need_443="true"
    fi

    if [[ "$need_80" == "false" && "$need_443" == "false" ]]; then
        log_ok "UFW 防火墙已放行 80 与 443 端口。"
        return 0
    fi

    log_warn "检测到 UFW 防火墙已开启，但以下端口尚未放行：$([[ "$need_80" == "true" ]] && printf '80/tcp ')$([[ "$need_443" == "true" ]] && printf '443/tcp')"
    if prompt_yes_no "是否现在通过 UFW 自动放行上述端口？" "Y"; then
        [[ "$need_80" == "true" ]] && ufw allow 80/tcp >>"$LOG_FILE" 2>&1 && log_ok "UFW 已放行 80/tcp"
        [[ "$need_443" == "true" ]] && ufw allow 443/tcp >>"$LOG_FILE" 2>&1 && log_ok "UFW 已放行 443/tcp"
    else
        log_warn "未修改 UFW 规则，请注意 80 端口不通会导致证书申请失败。"
    fi
}

# ----------------------------- 模块 1: Nginx 与伪装站点 -----------------------------
nginx_is_installed() {
    command -v nginx >/dev/null 2>&1
}

nginx_version() {
    nginx -v 2>&1 | sed -nE 's#.*nginx/([0-9]+\.[0-9]+\.[0-9]+).*#\1#p'
}

nginx_supports_http2_directive() {
    local ver
    ver="$(nginx_version)"
    [[ -z "$ver" ]] && return 1
    # Nginx >= 1.25.1 引入独立 http2 on; 指令并弃用 listen ... http2
    local lowest
    lowest="$(printf '%s\n%s\n' "1.25.1" "$ver" | sort -V | head -n 1)"
    [[ "$lowest" == "1.25.1" ]]
}

install_base_tools() {
    log_step "安装基础工具与 Nginx"
    apt_safe_update || return 1
    apt_safe_install nginx curl socat cron ca-certificates openssl dnsutils gnupg || return 1

    systemctl enable --now cron >>"$LOG_FILE" 2>&1 || log_warn "启用 cron 服务失败，请检查。"
    systemctl enable nginx >>"$LOG_FILE" 2>&1 || true

    # 检查 80 端口冲突后再启动 nginx
    check_and_resolve_port_80 || return 1

    if ! systemctl is-active --quiet nginx; then
        if ! systemctl start nginx >>"$LOG_FILE" 2>&1; then
            log_err "Nginx 启动失败，请检查 nginx -t 与日志。"
            nginx -t 2>&1 || true
            return 1
        fi
    fi
    log_ok "Nginx ($(nginx_version)) 及基础工具就绪。"
}

setup_site_files() {
    local d="$1"
    local force_overwrite="${2:-false}"
    local webroot="${WEB_BASE_DIR}/${d}"
    local index_file="${webroot}/index.html"

    mkdir -p "${webroot}/.well-known/acme-challenge"

    if [[ -f "$index_file" && "$force_overwrite" != "true" ]]; then
        log_ok "检测到已有首页文件 ${index_file}，按策略保留不覆盖。"
        return 0
    fi

    if [[ -f "$index_file" && "$force_overwrite" == "true" ]]; then
        local bak="${index_file}.bak.$(date '+%Y%m%d%H%M%S')"
        cp -a "$index_file" "$bak"
        log_info "已备份原首页至: ${bak}"
    fi

    cat >"$index_file" <<EOF
<!DOCTYPE html>
<html lang="zh-CN">
<head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>${d}</title>
    <style>
        body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; margin: 0; min-height: 100vh; display: flex; align-items: center; justify-content: center; background: #f5f7fa; color: #2c3e50; }
        .card { background: #fff; padding: 2.5rem 3rem; border-radius: 12px; box-shadow: 0 8px 30px rgba(0,0,0,0.06); text-align: center; max-width: 480px; }
        h1 { margin-top: 0; font-size: 1.6rem; }
        p { color: #5c6b7a; line-height: 1.6; }
    </style>
</head>
<body>
    <div class="card">
        <h1>你好，这里是 ${d}</h1>
        <p>这是一个个人网站，正在持续建设与完善中。</p>
    </div>
</body>
</html>
EOF
    log_ok "已生成默认站点首页: ${index_file}"
}

nginx_uses_sites_enabled() {
    local main_conf="/etc/nginx/nginx.conf"
    [[ -r "$main_conf" ]] || return 0
    grep -qE '^[[:space:]]*include[[:space:]]+/etc/nginx/sites-enabled/' "$main_conf"
}

_apply_nginx_config_safely() {
    local d="$1"
    local tmp_conf="$2"
    local use_sites_dir="true"
    nginx_uses_sites_enabled || use_sites_dir="false"

    local target_conf=""
    local enabled=""
    local backup=""

    if [[ "$use_sites_dir" == "true" ]]; then
        target_conf="/etc/nginx/sites-available/${d}"
        enabled="/etc/nginx/sites-enabled/${d}"
        mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled
    else
        target_conf="/etc/nginx/conf.d/${d}.conf"
        mkdir -p /etc/nginx/conf.d
        log_info "检测到 /etc/nginx/nginx.conf 未加载 sites-enabled，已自动适配写入 ${target_conf}。"
    fi

    if [[ -f "$target_conf" ]]; then
        backup="${target_conf}.vps-deploy.bak"
        cp -a "$target_conf" "$backup"
    fi

    cp -f "$tmp_conf" "$target_conf"
    if [[ "$use_sites_dir" == "true" ]]; then
        ln -sf "$target_conf" "$enabled"
        rm -f /etc/nginx/sites-enabled/default
    else
        [[ -f /etc/nginx/conf.d/default.conf ]] && mv -f /etc/nginx/conf.d/default.conf /etc/nginx/conf.d/default.conf.disabled 2>/dev/null || true
    fi

    if nginx -t >>"$LOG_FILE" 2>&1; then
        if systemctl is-active --quiet nginx; then
            systemctl reload nginx >>"$LOG_FILE" 2>&1 || systemctl restart nginx >>"$LOG_FILE" 2>&1
        else
            systemctl start nginx >>"$LOG_FILE" 2>&1
        fi
        rm -f "$backup"
        log_ok "Nginx 配置校验通过并已生效 (${target_conf})。"
        return 0
    else
        log_err "Nginx 配置校验失败，正在自动回滚！"
        nginx -t 2>&1 || true
        if [[ -n "$backup" && -f "$backup" ]]; then
            mv -f "$backup" "$target_conf"
            nginx -t >/dev/null 2>&1 && systemctl reload nginx >/dev/null 2>&1 || true
            log_warn "已回滚至先前的 Nginx 配置。"
        else
            rm -f "$target_conf"
            [[ -n "$enabled" ]] && rm -f "$enabled"
        fi
        return 1
    fi
}

write_nginx_http_config() {
    local d="$1"
    local webroot="${WEB_BASE_DIR}/${d}"
    local tmp_conf
    tmp_conf="$(mktemp)"

    detect_ipv6
    {
        printf 'server {\n'
        printf '    listen 80;\n'
        [[ "$IPV6_ENABLED" == "true" ]] && printf '    listen [::]:80;\n'
        printf '    server_name %s;\n' "$d"
        printf '    root %s;\n' "$webroot"
        printf '    index index.html;\n\n'
        printf '    location /.well-known/acme-challenge/ {\n'
        printf '        root %s;\n' "$webroot"
        printf '    }\n\n'
        printf '    location / {\n'
        printf '        try_files $uri $uri/ =404;\n'
        printf '    }\n'
        printf '}\n'
    } >"$tmp_conf"

    local rc=0
    _apply_nginx_config_safely "$d" "$tmp_conf" || rc=$?
    rm -f "$tmp_conf"
    return "$rc"
}

write_nginx_full_config() {
    local d="$1"
    local port="$2"
    local webroot="${WEB_BASE_DIR}/${d}"
    local cert_dir="${CERT_BASE_DIR}/${d}"
    local fullchain="${cert_dir}/fullchain.pem"
    local privkey="${cert_dir}/privkey.pem"

    if [[ ! -s "$fullchain" || ! -s "$privkey" ]]; then
        log_err "未找到有效证书文件 (${cert_dir})，无法写入 HTTPS 回落配置。"
        return 1
    fi

    check_and_resolve_fallback_port || return 1
    port="$FALLBACK_PORT"

    local tmp_conf
    tmp_conf="$(mktemp)"

    detect_ipv6
    {
        printf 'server {\n'
        printf '    listen 80;\n'
        [[ "$IPV6_ENABLED" == "true" ]] && printf '    listen [::]:80;\n'
        printf '    server_name %s;\n' "$d"
        printf '    root %s;\n' "$webroot"
        printf '    index index.html;\n\n'
        printf '    location /.well-known/acme-challenge/ {\n'
        printf '        root %s;\n' "$webroot"
        printf '    }\n\n'
        printf '    location / {\n'
        printf '        try_files $uri $uri/ =404;\n'
        printf '    }\n'
        printf '}\n\n'
        printf 'server {\n'
        if nginx_supports_http2_directive; then
            printf '    listen 127.0.0.1:%s ssl;\n' "$port"
            printf '    http2 on;\n'
        else
            printf '    listen 127.0.0.1:%s ssl http2;\n' "$port"
        fi
        printf '    server_name %s;\n' "$d"
        printf '    root %s;\n' "$webroot"
        printf '    index index.html;\n\n'
        printf '    ssl_certificate %s;\n' "$fullchain"
        printf '    ssl_certificate_key %s;\n' "$privkey"
        printf '    ssl_protocols TLSv1.2 TLSv1.3;\n'
        printf '    ssl_session_cache shared:SSL:10m;\n'
        printf '    ssl_session_timeout 10m;\n\n'
        printf '    location / {\n'
        printf '        try_files $uri $uri/ =404;\n'
        printf '    }\n'
        printf '}\n'
    } >"$tmp_conf"

    local rc=0
    _apply_nginx_config_safely "$d" "$tmp_conf" || rc=$?
    rm -f "$tmp_conf"
    [[ "$rc" -ne 0 ]] && return "$rc"

    # 验证本地 HTTPS 回落端口
    local code
    code="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 \
        --resolve "${d}:${port}:127.0.0.1" "https://${d}:${port}/" 2>/dev/null || printf '000')"
    if [[ "$code" == "200" ]]; then
        log_ok "本地回落验证通过: https://${d}:${port}/ -> HTTP ${code} (127.0.0.1:${port})"
    else
        log_warn "本地回落端口 ${port} 返回 HTTP ${code}（若首页非 index.html 请自行核对站点目录）。"
    fi
    return 0
}

verify_http_challenge_reachability() {
    local d="$1"
    local webroot="${WEB_BASE_DIR}/${d}"
    local token="vps-deploy-probe-$(date +%s)-$$"
    local probe_file="${webroot}/.well-known/acme-challenge/${token}"
    mkdir -p "${webroot}/.well-known/acme-challenge"
    printf '%s' "$token" >"$probe_file"
    _ACTIVE_PROBE_FILE="$probe_file"

    # 1. 本机回环测试
    local local_resp
    local_resp="$(curl -sS --max-time 5 -H "Host: ${d}" "http://127.0.0.1/.well-known/acme-challenge/${token}" 2>/dev/null || true)"
    if [[ "$local_resp" != "$token" ]]; then
        rm -f "$probe_file"
        _ACTIVE_PROBE_FILE=""
        log_err "本机 80 端口验证路径测试失败，请检查 Nginx 配置！"
        return 1
    fi
    log_ok "本机 HTTP-01 验证通道正常 (127.0.0.1:80)。"

    # 2. 通过域名外网回环测试（避免浪费 Let's Encrypt 限频）
    while true; do
        local ext_resp
        ext_resp="$(curl -sSL --max-time 10 "http://${d}/.well-known/acme-challenge/${token}" 2>/dev/null || true)"
        if [[ "$ext_resp" == "$token" ]]; then
            rm -f "$probe_file"
            _ACTIVE_PROBE_FILE=""
            log_ok "公网域名 HTTP-01 验证通道正常 (http://${d}/.well-known/acme-challenge/)。"
            return 0
        fi

        log_warn "通过域名 http://${d} 访问验证探针失败（未拿到预期响应）。"
        log_warn "可能原因：① 云服务商安全组未开放 80 端口；② 本机防火墙未放行 80；③ DNS 未生效；④ Cloudflare 开启了强制 HTTPS 重定向；⑤ 机房屏蔽了回环访问。"
        printf "\n请选择处理方式：\n"
        printf "  1) 重新测试外网探针\n"
        printf "  2) 忽略探针失败，直接尝试向 Let's Encrypt 申请证书（机房禁 Hairpin NAT 时选此项）\n"
        printf "  3) 中止签发，先去排查\n"
        local choice=""
        prompt_input choice "请输入选项" "1" || return 1
        case "$choice" in
            1) continue ;;
            2)
                rm -f "$probe_file"
                _ACTIVE_PROBE_FILE=""
                log_warn "用户选择跳过外网探针，继续申请证书。"
                return 0
                ;;
            *)
                rm -f "$probe_file"
                _ACTIVE_PROBE_FILE=""
                return 1
                ;;
        esac
    done
}

# ----------------------------- 模块 2: SSL 证书与自动续期 -----------------------------
create_cert_reload_hook() {
    cat >"$CERT_RELOAD_HOOK" <<'EOF'
#!/usr/bin/env bash
set -u
LOG_FILE="/var/log/vps-deploy.log"
log_hook() {
    printf '[%s] [CERT-HOOK] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG_FILE" 2>/dev/null || true
}

log_hook "开始执行证书续期联动重载..."

if systemctl is-active --quiet nginx 2>/dev/null; then
    if nginx -t >/dev/null 2>&1; then
        systemctl reload nginx && log_hook "nginx 已重载。" || log_hook "nginx 重载失败！"
    else
        log_hook "nginx -t 校验未通过，跳过重载 nginx。"
    fi
fi

if systemctl is-active --quiet x-ui 2>/dev/null; then
    systemctl restart x-ui && log_hook "x-ui 已重启并加载新证书。" || log_hook "x-ui 重启失败！"
fi
EOF
    chmod 755 "$CERT_RELOAD_HOOK"
    log_ok "已部署证书续期联动重载脚本: ${CERT_RELOAD_HOOK} (Nginx + x-ui)"
}

_cert_file_days_left() {
    local pem="$1"
    [[ -s "$pem" ]] || { printf ''; return 1; }

    local end_date end_ts now_ts
    end_date="$(openssl x509 -in "$pem" -noout -enddate 2>/dev/null | cut -d= -f2- || true)"
    [[ -z "$end_date" ]] && { printf ''; return 1; }
    end_ts="$(date -d "$end_date" +%s 2>/dev/null || true)"
    now_ts="$(date +%s)"
    [[ -z "$end_ts" ]] && { printf ''; return 1; }

    printf '%d' $(( (end_ts - now_ts) / 86400 ))
}

_cert_file_is_staging() {
    local pem="$1"
    [[ -s "$pem" ]] || return 1
    openssl x509 -in "$pem" -noout -issuer 2>/dev/null | grep -qiE 'STAGING|Fake LE|Pretend Pear|Artificial Apricot'
}

_cert_file_matches_domain() {
    local pem="$1"
    local d="$2"
    [[ -s "$pem" ]] || return 1
    # 拒绝把 Staging 测试证书当正式证书复用
    _cert_file_is_staging "$pem" && return 1
    local escaped_d="${d//./\\.}"
    openssl x509 -in "$pem" -noout -text 2>/dev/null | grep -qiE "(^|[^a-z0-9.-])DNS:${escaped_d}([^a-z0-9.-]|$)"
}

_cert_and_key_pair_valid() {
    local pem="$1"
    local key="$2"
    [[ -s "$pem" && -s "$key" ]] || return 1
    local pub_cert pub_key
    pub_cert="$(openssl x509 -in "$pem" -pubkey -noout 2>/dev/null || true)"
    pub_key="$(openssl pkey -in "$key" -pubout 2>/dev/null || true)"
    [[ -n "$pub_cert" && "$pub_cert" == "$pub_key" ]]
}

get_cert_days_left() {
    local d="$1"
    _cert_file_days_left "${CERT_BASE_DIR}/${d}/fullchain.pem"
}

cert_matches_domain() {
    local d="$1"
    _cert_file_matches_domain "${CERT_BASE_DIR}/${d}/fullchain.pem" "$d"
}

# Layer 2: 查找 acme.sh 本地缓存中是否已有该域名的有效正式证书（切回旧域名或重建目录时零限频复用）
find_valid_acme_cached_cert() {
    local d="$1"
    local dir=""
    for dir in "${ACME_HOME}/${d}_ecc" "${ACME_HOME}/${d}"; do
        local cer="${dir}/${d}.cer"
        local key="${dir}/${d}.key"
        if _cert_file_matches_domain "$cer" "$d" && _cert_and_key_pair_valid "$cer" "$key"; then
            local days
            days="$(_cert_file_days_left "$cer" || true)"
            if [[ -n "$days" && "$days" -gt 30 ]]; then
                printf '%s|%s' "$dir" "$days"
                return 0
            fi
        fi
    done
    return 1
}

# Layer 3: 记录并统计签发历史，防止新域名反复申请触发 Let's Encrypt 限频
record_cert_attempt() {
    local d="$1"
    local mode="$2"   # prod | staging
    local result="$3" # ok | fail
    mkdir -p "$CONFIG_DIR" 2>/dev/null || true
    printf '%s|%s|%s|%s\n' "$(date +%s)" "$d" "$mode" "$result" >>"$CERT_HISTORY_FILE" 2>/dev/null || true
}

count_cert_attempts() {
    local d="$1"
    local window_sec="$2"
    local mode="$3"
    local result="$4"
    [[ -r "$CERT_HISTORY_FILE" ]] || { printf '0'; return 0; }
    local cutoff=$(( $(date +%s) - window_sec ))
    awk -F'|' -v d="$d" -v c="$cutoff" -v m="$mode" -v r="$result" '
        $1+0 >= c && $2 == d && $3 == m && $4 == r { cnt++ }
        END { print cnt+0 }
    ' "$CERT_HISTORY_FILE" 2>/dev/null || printf '0'
}

# 使用独立临时 cert-home 跑 Staging 预演，绝不污染正式证书目录也不消耗正式限频
test_cert_staging() {
    local d="$1"
    local webroot="${WEB_BASE_DIR}/${d}"
    install_acme_sh "$EMAIL" || return 1
    verify_http_challenge_reachability "$d" || return 1

    local tmp_home
    tmp_home="$(mktemp -d)"
    log_info "正在使用 Let's Encrypt Staging 测试环境预演签发 (${d})，不消耗正式配额..."
    local rc=0
    "$ACME_BIN" --issue --staging --test -d "$d" --webroot "$webroot" \
        --cert-home "$tmp_home" --server letsencrypt_test >>"$LOG_FILE" 2>&1 || rc=$?
    rm -rf "$tmp_home"

    if [[ "$rc" -eq 0 ]]; then
        record_cert_attempt "$d" "staging" "ok"
        log_ok "Staging 预演签发成功！说明 DNS、80 端口与 Nginx 验证链路完全畅通。"
        return 0
    else
        record_cert_attempt "$d" "staging" "fail"
        log_err "Staging 预演失败 (退出码: ${rc})，已保护你的正式证书配额不被浪费！最近日志："
        tail -n 20 "$LOG_FILE"
        return 1
    fi
}

check_cert_rate_limit_guard() {
    local d="$1"
    local ok_7d fail_1h
    ok_7d="$(count_cert_attempts "$d" 604800 "prod" "ok")"
    fail_1h="$(count_cert_attempts "$d" 3600 "prod" "fail")"

    if (( ok_7d < 3 && fail_1h < 3 )); then
        return 0
    fi

    log_warn "触发证书防重签/限频保护！域名 ${d} 近期签发统计："
    printf "    近 7 天正式签发成功: %s 次  （Let's Encrypt 限额: 5 次 / 7 天）\n" "$ok_7d"
    printf "    近 1 小时正式失败  : %s 次  （Let's Encrypt 限额: 5 次 / 1 小时）\n" "$fail_1h"
    printf "\n为避免域名被 Let's Encrypt 临时封禁，建议先排查或使用测试环境验证：\n"
    printf "  1) 先跑 Let's Encrypt Staging 测试预演（零配额消耗，推荐）\n"
    printf "  2) 暂停本次正式申请，返回排查\n"
    printf "  3) 我已确认未超限，仍继续正式申请\n"

    local choice=""
    prompt_input choice "请输入选项" "1" || return 1
    case "$choice" in
        1)
            if test_cert_staging "$d"; then
                prompt_yes_no "Staging 预演已通过！是否现在签发正式证书？" "Y" && return 0 || return 1
            fi
            return 1
            ;;
        3)
            log_warn "用户确认忽略限频警告，继续申请正式证书。"
            return 0
            ;;
        *)
            log_info "已中止正式证书申请以保护限频配额。"
            return 1
            ;;
    esac
}

install_acme_sh() {
    local mail="${1:-}"
    [[ -z "$mail" && -n "$DOMAIN" ]] && mail="admin@${DOMAIN}"

    # 防止用户跳过模块 1 直接装证书时缺少 curl/socat/cron/openssl
    local missing_deps=()
    command -v curl >/dev/null 2>&1 || missing_deps+=(curl)
    command -v socat >/dev/null 2>&1 || missing_deps+=(socat)
    command -v openssl >/dev/null 2>&1 || missing_deps+=(openssl)
    command -v crontab >/dev/null 2>&1 || missing_deps+=(cron)
    if [[ "${#missing_deps[@]}" -gt 0 ]]; then
        apt_safe_update || return 1
        apt_safe_install "${missing_deps[@]}" || return 1
    fi

    if [[ ! -x "$ACME_BIN" ]]; then
        log_info "正在安装 acme.sh (注册邮箱: ${mail})..."
        local tmp_acme
        tmp_acme="$(mktemp)"
        if ! curl -fsSL --max-time 30 "https://get.acme.sh" -o "$tmp_acme"; then
            rm -f "$tmp_acme"
            log_err "下载 acme.sh 安装脚本失败，请检查网络连接。"
            return 1
        fi
        if ! sh "$tmp_acme" email="${mail}" >>"$LOG_FILE" 2>&1; then
            rm -f "$tmp_acme"
            log_err "acme.sh 安装失败，请查看日志: ${LOG_FILE}"
            tail -n 15 "$LOG_FILE"
            return 1
        fi
        rm -f "$tmp_acme"
        log_ok "acme.sh 安装完成。"
    else
        log_ok "检测到 acme.sh 已安装。"
    fi

    "$ACME_BIN" --set-default-ca --server letsencrypt >>"$LOG_FILE" 2>&1 || true

    # 确保 cron 定时任务存在
    systemctl enable --now cron >>"$LOG_FILE" 2>&1 || true
    if ! crontab -l 2>/dev/null | grep -q 'acme\.sh'; then
        log_info "未检测到 acme.sh 自动续期任务，正在补装 cron..."
        "$ACME_BIN" --install-cronjob >>"$LOG_FILE" 2>&1 || log_warn "安装 cron 任务异常，请手动检查 crontab -l。"
    fi
    if crontab -l 2>/dev/null | grep -q 'acme\.sh'; then
        log_ok "acme.sh 自动续期定时任务 (cron) 已就绪。"
    else
        log_warn "crontab 中仍未检测到 acme.sh 行，请稍后排查。"
    fi
}

issue_and_install_cert() {
    local d="$1"
    local force="${2:-false}"
    local webroot="${WEB_BASE_DIR}/${d}"
    local cert_dir="${CERT_BASE_DIR}/${d}"

    create_cert_reload_hook
    install_acme_sh "$EMAIL" || return 1

    local need_issue="true"
    local need_install="true"

    if [[ "$force" != "true" ]]; then
        # Layer 1: 检查 /root/cert/<域名>/ 下是否已有有效且私钥匹配的正式证书
        if cert_matches_domain "$d" && _cert_and_key_pair_valid "${cert_dir}/fullchain.pem" "${cert_dir}/privkey.pem"; then
            local days
            days="$(get_cert_days_left "$d" || true)"
            if [[ -n "$days" && "$days" -gt 30 ]]; then
                log_ok "[防重签 L1] 检测到 ${cert_dir} 已有有效正式证书（剩余 ${days} 天），直接复用，不重复向 Let's Encrypt 申请。"
                need_issue="false"
                # 若 acme.sh 缓存中存在该域名，仍同步一次 --install-cert 以确保续期钩子生效；否则保留现成证书不报错
                if ! find_valid_acme_cached_cert "$d" >/dev/null 2>&1; then
                    need_install="false"
                    log_info "已直接复用现有证书文件（非当前 acme.sh 目录签发，跳过 --install-cert 覆盖）。"
                fi
            fi
        fi

        # Layer 2: 若目标目录无证书，检查 acme.sh 本地缓存仓库（如切回旧域名时零配额恢复）
        if [[ "$need_issue" == "true" ]]; then
            local cache_hit=""
            if cache_hit="$(find_valid_acme_cached_cert "$d" 2>/dev/null)"; then
                local cache_dir="${cache_hit%|*}"
                local cache_days="${cache_hit#*|}"
                log_ok "[防重签 L2] 在 acme.sh 本地缓存 (${cache_dir}) 中命中有效正式证书（剩余 ${cache_days} 天），直接导出复用，不消耗签发限频！"
                need_issue="false"
            fi
        fi
    fi

    # Layer 3: 确实需要向 Let's Encrypt 申请时，先过限频守卫与外网 HTTP-01 探针
    if [[ "$need_issue" == "true" ]]; then
        check_cert_rate_limit_guard "$d" || return 1
        verify_http_challenge_reachability "$d" || return 1

        log_info "正在通过 Let's Encrypt (webroot 模式) 为 ${d} 签发正式证书..."
        local issue_args=(--issue -d "$d" --webroot "$webroot" --server letsencrypt)
        [[ "$force" == "true" ]] && issue_args+=(--force)

        local rc=0
        "$ACME_BIN" "${issue_args[@]}" >>"$LOG_FILE" 2>&1 || rc=$?
        if [[ "$rc" -eq 0 ]]; then
            record_cert_attempt "$d" "prod" "ok"
            log_ok "正式证书签发成功！"
        elif [[ "$rc" -eq 2 ]]; then
            log_ok "acme.sh 检测到证书未到续期窗口，自动跳过重复签发。"
        else
            record_cert_attempt "$d" "prod" "fail"
            log_err "证书签发失败 (退出码: ${rc})，最近日志如下："
            tail -n 25 "$LOG_FILE"
            return 1
        fi
    fi

    if [[ "$need_install" == "true" ]]; then
        mkdir -p "$cert_dir"
        chmod 700 "$cert_dir"
        log_info "正在将证书安装到固定目录 ${cert_dir} 并绑定自动重载钩子..."
        if "$ACME_BIN" --install-cert -d "$d" \
            --key-file "${cert_dir}/privkey.pem" \
            --fullchain-file "${cert_dir}/fullchain.pem" \
            --reloadcmd "${CERT_RELOAD_HOOK}" >>"$LOG_FILE" 2>&1; then
            chmod 600 "${cert_dir}/privkey.pem" 2>/dev/null || true
            chmod 644 "${cert_dir}/fullchain.pem" 2>/dev/null || true
            log_ok "证书已安装至 ${cert_dir}，续期时将自动重载 Nginx 与 3x-ui。"
        else
            log_err "acme.sh --install-cert 失败，请查看日志: ${LOG_FILE}"
            return 1
        fi
    fi

    show_cert_details "$d"
}

show_cert_details() {
    local d="$1"
    local pem="${CERT_BASE_DIR}/${d}/fullchain.pem"
    if [[ ! -s "$pem" ]]; then
        log_warn "未找到证书文件: ${pem}"
        return 1
    fi
    local days
    days="$(get_cert_days_left "$d" || printf '?')"
    printf "\n${C_BOLD}证书详情 (${d}):${C_RESET}\n"
    openssl x509 -in "$pem" -noout -subject -issuer -dates -ext subjectAltName 2>/dev/null | sed 's/^/  /'
    printf "  剩余有效期: %s 天\n" "$days"
    printf "  公钥路径  : %s\n" "$pem"
    printf "  私钥路径  : %s\n" "${CERT_BASE_DIR}/${d}/privkey.pem"
    local cron_line
    cron_line="$(crontab -l 2>/dev/null | grep 'acme\.sh' | head -n 1 || true)"
    printf "  自动续期  : %s\n" "${cron_line:-未配置 (需要修复)}"
}

# ----------------------------- 模块 3: Docker 与 Compose -----------------------------
docker_is_installed() {
    command -v docker >/dev/null 2>&1
}

install_docker_module() {
    log_step "安装 Docker Engine 与 Compose 插件 (系统: ${DOCKER_DISTRO}/${OS_CODENAME})"

    # 仅清理实际存在的冲突旧包
    local old_pkgs=(docker.io docker-compose docker-compose-v2 docker-doc podman-docker containerd runc)
    local to_remove=()
    local p=""
    for p in "${old_pkgs[@]}"; do
        if dpkg -s "$p" >/dev/null 2>&1; then
            to_remove+=("$p")
        fi
    done
    if [[ "${#to_remove[@]}" -gt 0 ]]; then
        log_info "清理可能冲突的旧包: ${to_remove[*]}"
        apt_safe_remove "${to_remove[@]}"
    fi

    apt_safe_update || return 1
    apt_safe_install ca-certificates curl || return 1

    install -m 0755 -d /etc/apt/keyrings
    local gpg_url="https://download.docker.com/linux/${DOCKER_DISTRO}/gpg"
    log_info "下载 Docker 官方 GPG 密钥 (${gpg_url})..."
    if ! curl -fsSL --max-time 25 "$gpg_url" -o /etc/apt/keyrings/docker.asc; then
        log_err "下载 Docker GPG 密钥失败，请检查网络连接。"
        return 1
    fi
    chmod a+r /etc/apt/keyrings/docker.asc

    # 清除旧格式 docker.list 避免 apt 重复源告警
    rm -f /etc/apt/sources.list.d/docker.list

    cat >/etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/${DOCKER_DISTRO}
Suites: ${OS_CODENAME}
Components: stable
Architectures: ${SYS_ARCH}
Signed-By: /etc/apt/keyrings/docker.asc
EOF

    apt_safe_update || return 1
    apt_safe_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin || return 1

    systemctl enable --now docker >>"$LOG_FILE" 2>&1 || true
    if docker --version >/dev/null 2>&1; then
        log_ok "Docker 安装成功: $(docker --version)"
        log_ok "Compose 插件: $(docker compose version 2>/dev/null || printf '未检测到')"
    else
        log_err "Docker 安装后验证失败，请查看日志: ${LOG_FILE}"
        return 1
    fi
}

# ----------------------------- 模块 4: 3x-ui 面板 -----------------------------
xui_is_installed() {
    command -v x-ui >/dev/null 2>&1 || [[ -f /etc/systemd/system/x-ui.service ]]
}

print_xui_integration_info() {
    local d="${DOMAIN:-<尚未配置域名>}"
    local port="${FALLBACK_PORT:-8443}"
    printf "\n${C_BOLD}${C_CYAN}┌────────────────────────────────────────────────────────────────────┐${C_RESET}\n"
    printf "${C_BOLD}${C_CYAN}│                    3x-ui 面板与节点对接参数参考                    │${C_RESET}\n"
    printf "${C_BOLD}${C_CYAN}├────────────────────────────────────────────────────────────────────┤${C_RESET}\n"
    printf "  域名 (Domain)        : ${C_GREEN}%s${C_RESET}\n" "$d"
    printf "  证书公钥 (Fullchain) : ${C_GREEN}%s/%s/fullchain.pem${C_RESET}\n" "$CERT_BASE_DIR" "$d"
    printf "  证书私钥 (Privkey)   : ${C_GREEN}%s/%s/privkey.pem${C_RESET}\n" "$CERT_BASE_DIR" "$d"
    printf "  Nginx 回落目标       : ${C_GREEN}127.0.0.1:%s${C_RESET}\n" "$port"
    printf "  自动续期联动钩子     : ${C_GREEN}%s${C_RESET}\n" "$CERT_RELOAD_HOOK"
    printf "  3x-ui 原生管理命令   : ${C_CYAN}x-ui${C_RESET} （终端直接输入即可进入 3x-ui 菜单）\n"
    printf "${C_BOLD}${C_CYAN}└────────────────────────────────────────────────────────────────────┘${C_RESET}\n"
}

backup_xui_database() {
    local db="/etc/x-ui/x-ui.db"
    if [[ -f "$db" ]]; then
        local bak="/root/x-ui-db-backup-$(date '+%Y%m%d%H%M%S').db"
        if cp -a "$db" "$bak" 2>/dev/null; then
            log_ok "已自动备份现有 3x-ui 数据库至: ${bak}"
            return 0
        else
            log_warn "自动备份 ${db} 失败，请手动确认备份。"
            return 1
        fi
    fi
    return 0
}

install_xui_module() {
    log_step "安装 3x-ui 面板"
    check_port_443_advisory

    # 若已有面板数据库，升级/重装前静默自动备份防跨分支数据风险
    backup_xui_database

    if ! command -v curl >/dev/null 2>&1; then
        apt_safe_update || return 1
        apt_safe_install curl ca-certificates || return 1
    fi

    log_info "正在检测 GitHub 安装源连通性..."
    local tmp_xui
    tmp_xui="$(mktemp)"
    if ! curl -fsSL --max-time 30 "$XUI_INSTALL_URL" -o "$tmp_xui"; then
        rm -f "$tmp_xui"
        log_err "无法从 GitHub 下载 3x-ui 安装脚本 (${XUI_INSTALL_URL})，请检查网络。"
        return 1
    fi

    print_xui_integration_info
    printf "\n${C_YELLOW}提示: 接下来将运行 3x-ui 官方交互式安装脚本，请按提示完成端口/账号设置。${C_RESET}\n"
    pause_enter "准备好后按回车开始安装 3x-ui..."

    local rc=0
    bash "$tmp_xui" </dev/tty || rc=$?
    rm -f "$tmp_xui"

    if [[ "$rc" -eq 0 ]] || xui_is_installed; then
        log_ok "3x-ui 安装流程结束！以后在终端直接输入 'x-ui' 即可打开 3x-ui 原生管理菜单。"
        print_xui_integration_info
        return 0
    else
        log_err "3x-ui 安装脚本退出异常 (退出码: ${rc})。"
        return 1
    fi
}

# ----------------------------- 状态看板与深度健康检查 -----------------------------
_badge_status() {
    local state="$1"
    case "$state" in
        ok)   printf "${C_GREEN}[运行中]${C_RESET}" ;;
        good) printf "${C_GREEN}[ 正 常 ]${C_RESET}" ;;
        warn) printf "${C_YELLOW}[ 异 常 ]${C_RESET}" ;;
        stop) printf "${C_YELLOW}[已停止]${C_RESET}" ;;
        none) printf "${C_DIM}[未安装]${C_RESET}" ;;
        *)    printf "[%s]" "$state" ;;
    esac
}

print_status_dashboard() {
    load_config
    detect_ipv6

    local nginx_st nginx_info
    if nginx_is_installed; then
        local nv
        nv="$(nginx_version)"
        if systemctl is-active --quiet nginx; then
            nginx_st="$(_badge_status ok)"
        else
            nginx_st="$(_badge_status stop)"
        fi
        nginx_info="v${nv:-?} | 80: $(port_summary 80) | ${FALLBACK_PORT}: $(port_summary "$FALLBACK_PORT")"
    else
        nginx_st="$(_badge_status none)"
        nginx_info="尚未安装"
    fi

    local cert_st cert_info
    if [[ -n "$DOMAIN" && -s "${CERT_BASE_DIR}/${DOMAIN}/fullchain.pem" ]]; then
        local days
        days="$(get_cert_days_left "$DOMAIN" || printf '?')"
        local cron_txt="cron 缺失"
        crontab -l 2>/dev/null | grep -q 'acme\.sh' && cron_txt="自动续期已启用"
        if [[ "$days" =~ ^-?[0-9]+$ && "$days" -gt 15 ]]; then
            cert_st="$(_badge_status good)"
        else
            cert_st="$(_badge_status warn)"
        fi
        cert_info="剩余 ${days} 天 | ${cron_txt}"
    elif [[ -x "$ACME_BIN" ]]; then
        cert_st="$(_badge_status warn)"
        cert_info="acme.sh 已装，但尚未为当前域名签发证书"
    else
        cert_st="$(_badge_status none)"
        cert_info="尚未申请证书"
    fi

    local docker_st docker_info
    if docker_is_installed; then
        local dv cv running_c
        dv="$(docker --version 2>/dev/null | awk '{print $3}' | tr -d ',')"
        cv="$(docker compose version --short 2>/dev/null || printf '无')"
        if systemctl is-active --quiet docker; then
            docker_st="$(_badge_status ok)"
            running_c="$(docker ps -q 2>/dev/null | wc -l | tr -d ' ')"
            docker_info="v${dv:-?} | Compose ${cv} | 运行容器: ${running_c}"
        else
            docker_st="$(_badge_status stop)"
            docker_info="v${dv:-?} | 服务未运行"
        fi
    else
        docker_st="$(_badge_status none)"
        docker_info="未安装（可选模块）"
    fi

    local xui_st xui_info
    if xui_is_installed; then
        if systemctl is-active --quiet x-ui; then
            xui_st="$(_badge_status ok)"
        else
            xui_st="$(_badge_status stop)"
        fi
        xui_info="443 端口: $(port_summary 443)"
    else
        xui_st="$(_badge_status none)"
        xui_info="443 端口: $(port_summary 443)"
    fi

    printf "\n${C_BOLD}${C_CYAN}==================== VPS 一键部署与管理面板 v%s ====================${C_RESET}\n" "$SCRIPT_VERSION"
    printf " 系统: %-34s | IPv6: %s\n" "${OS_PRETTY}" "$([[ "$IPV6_ENABLED" == "true" ]] && printf '可用' || printf '未启用')"
    printf " 域名: ${C_WHITE}%-34s${C_RESET} | 回落: ${C_WHITE}127.0.0.1:%s${C_RESET}\n" "${DOMAIN:-未配置}" "$FALLBACK_PORT"
    hr_line
    printf "  Nginx   : %b  %s\n" "$nginx_st" "$nginx_info"
    printf "  SSL证书 : %b  %s\n" "$cert_st" "$cert_info"
    printf "  Docker  : %b  %s\n" "$docker_st" "$docker_info"
    printf "  3x-ui   : %b  %s\n" "$xui_st" "$xui_info"
    printf "${C_BOLD}${C_CYAN}========================================================================${C_RESET}\n"
}

run_deep_health_check() {
    load_config
    detect_ipv6
    log_step "执行系统与全模块深度健康检查"

    printf "\n[1] 系统与 APT 状态\n"
    printf "    系统版本: %s (%s / %s)\n" "$OS_PRETTY" "$DOCKER_DISTRO" "$SYS_ARCH"
    local holders
    holders="$(_find_apt_lock_holders)"
    if [[ -z "$holders" ]]; then
        log_ok "APT/DPKG 无占锁，可正常安装/更新。"
    else
        log_warn "APT/DPKG 当前被占用:"
        _describe_pids "$holders"
    fi

    printf "\n[2] 端口监听状态\n"
    printf "    80   端口: %s\n" "$(port_summary 80)"
    printf "    443  端口: %s\n" "$(port_summary 443)"
    printf "    %-4s 端口: %s\n" "$FALLBACK_PORT" "$(port_summary "$FALLBACK_PORT")"

    printf "\n[3] 防火墙 (UFW) 状态\n"
    if command -v ufw >/dev/null 2>&1; then
        ufw status 2>/dev/null | sed 's/^/    /'
    else
        printf "    未安装 UFW\n"
    fi

    printf "\n[4] 域名与公网连通性\n"
    fetch_public_ips
    printf "    本机公网 IPv4: %s\n" "${PUBLIC_IPV4:-未获取到}"
    [[ -n "$PUBLIC_IPV6" ]] && printf "    本机公网 IPv6: %s\n" "$PUBLIC_IPV6"
    if [[ -n "$DOMAIN" ]]; then
        printf "    当前配置域名 : %s\n" "$DOMAIN"
        local a_recs aaaa_recs
        a_recs="$(resolve_domain_a "$DOMAIN" | paste -sd ',' - || true)"
        aaaa_recs="$(resolve_domain_aaaa "$DOMAIN" | paste -sd ',' - || true)"
        printf "    DNS A 记录   : %s\n" "${a_recs:-无}"
        [[ -n "$aaaa_recs" ]] && printf "    DNS AAAA 记录: %s\n" "$aaaa_recs"
    else
        log_warn "尚未配置域名。"
    fi

    printf "\n[5] Nginx 与本地站点检查\n"
    if nginx_is_installed; then
        if nginx -t >/dev/null 2>&1; then
            log_ok "nginx -t 配置语法校验通过。"
        else
            log_err "nginx -t 校验失败！"
            nginx -t 2>&1 | sed 's/^/    /'
        fi
        if [[ -n "$DOMAIN" ]]; then
            local c80 cfb
            c80="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -H "Host: ${DOMAIN}" "http://127.0.0.1/" 2>/dev/null || printf '000')"
            cfb="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 5 --resolve "${DOMAIN}:${FALLBACK_PORT}:127.0.0.1" "https://${DOMAIN}:${FALLBACK_PORT}/" 2>/dev/null || printf '000')"
            printf "    本机 HTTP 80 测试       : HTTP %s\n" "$c80"
            printf "    本机 HTTPS %s 回落测试: HTTP %s\n" "$FALLBACK_PORT" "$cfb"
        fi
    else
        log_warn "Nginx 未安装。"
    fi

    printf "\n[6] SSL 证书与自动续期\n"
    if [[ -n "$DOMAIN" && -s "${CERT_BASE_DIR}/${DOMAIN}/fullchain.pem" ]]; then
        show_cert_details "$DOMAIN"
        [[ -x "$CERT_RELOAD_HOOK" ]] && log_ok "联动重载脚本正常: ${CERT_RELOAD_HOOK}" || log_warn "缺少重载脚本: ${CERT_RELOAD_HOOK}"
    else
        log_warn "尚未为当前域名安装证书。"
    fi

    printf "\n[7] Docker 与 3x-ui\n"
    if docker_is_installed; then
        printf "    Docker : %s | 服务: %s\n" "$(docker --version 2>/dev/null)" "$(systemctl is-active docker 2>/dev/null || printf 'inactive')"
        printf "    Compose: %s\n" "$(docker compose version 2>/dev/null || printf '未安装')"
    else
        printf "    Docker : 未安装\n"
    fi
    if xui_is_installed; then
        printf "    3x-ui  : 已安装 | 服务: %s\n" "$(systemctl is-active x-ui 2>/dev/null || printf 'inactive')"
    else
        printf "    3x-ui  : 未安装\n"
    fi
}

# ----------------------------- 已有软件与版本差异体检（可选独立功能） -----------------------------
_apt_pkg_versions() {
    local pkg="$1"
    local installed="(none)"
    local candidate="(none)"
    if command -v apt-cache >/dev/null 2>&1; then
        local policy
        policy="$(apt-cache policy "$pkg" 2>/dev/null || true)"
        installed="$(printf '%s\n' "$policy" | awk '/Installed:/ {print $2; exit}')"
        candidate="$(printf '%s\n' "$policy" | awk '/Candidate:/ {print $2; exit}')"
    fi
    printf '%s|%s' "${installed:-(none)}" "${candidate:-(none)}"
}

_audit_tag() {
    local level="$1"
    case "$level" in
        ok)       printf "${C_GREEN}[ 正常 ]${C_RESET}" ;;
        info)     printf "${C_CYAN}[ 信息 ]${C_RESET}" ;;
        warn)     printf "${C_YELLOW}[ 注意 ]${C_RESET}" ;;
        conflict) printf "${C_RED}[ 冲突 ]${C_RESET}" ;;
        *)        printf "[%s]" "$level" ;;
    esac
}

run_software_audit() {
    local interactive="${1:-true}"
    load_config
    log_step "开始执行「已有软件与版本差异体检」（仅只读检测，不会自动改动系统）"

    local warn_cnt=0
    local conflict_cnt=0

    # 记录可选项标志（供体检后按需修复菜单动态展示）
    local found_web_conflicts=()
    local found_certbot_active="false"
    local found_acme_installed="false"
    local found_docker_legacy="false"
    local found_docker_snap="false"
    local found_docker_no_compose="false"
    local found_docker_running_cnt=0
    local found_xui_db="false"

    # ---------------- [1] Nginx 与同类 Web 服务 ----------------
    printf "\n${C_BOLD}[1/5] Nginx 与同类 Web 服务检测${C_RESET}\n"
    if nginx_is_installed; then
        local nginx_bin nginx_ver nginx_pkg nginx_src="未知"
        nginx_bin="$(command -v nginx)"
        nginx_ver="$(nginx_version)"
        nginx_pkg="$(dpkg -S "$nginx_bin" 2>/dev/null | cut -d: -f1 | head -n 1 || true)"

        if [[ -z "$nginx_pkg" ]]; then
            nginx_src="源码编译 / 第三方面板安装 (${nginx_bin})"
            printf "  %b Nginx v%s | 来源: %s\n" "$(_audit_tag warn)" "${nginx_ver:-?}" "$nginx_src"
            printf "           提示: 非 APT 安装的 Nginx，升级/卸载将不受 apt 管理，建议核对配置路径。\n"
            warn_cnt=$((warn_cnt + 1))
        else
            local vers inst cand
            vers="$(_apt_pkg_versions "$nginx_pkg")"
            inst="${vers%|*}"
            cand="${vers#*|}"
            if apt-cache policy "$nginx_pkg" 2>/dev/null | grep -qi 'nginx\.org'; then
                nginx_src="nginx.org 官方源 (${nginx_pkg})"
            else
                nginx_src="系统发行版源 (${nginx_pkg})"
            fi
            if [[ "$inst" != "(none)" && "$cand" != "(none)" && "$inst" != "$cand" ]]; then
                printf "  %b Nginx v%s | 来源: %s | 源有新版可用 (%s -> %s)\n" \
                    "$(_audit_tag warn)" "${nginx_ver:-?}" "$nginx_src" "$inst" "$cand"
                warn_cnt=$((warn_cnt + 1))
            else
                printf "  %b Nginx v%s | 来源: %s | 已是当前源最新版\n" \
                    "$(_audit_tag ok)" "${nginx_ver:-?}" "$nginx_src"
            fi
        fi

        # 检查 nginx.conf 加载路径
        if [[ -r /etc/nginx/nginx.conf ]]; then
            if nginx_uses_sites_enabled; then
                printf "  %b 配置目录模式: sites-enabled/*（标准 Debian/Ubuntu 结构）\n" "$(_audit_tag ok)"
            elif grep -qE '^[[:space:]]*include[[:space:]]+/etc/nginx/conf\.d/' /etc/nginx/nginx.conf; then
                printf "  %b 配置目录模式: 仅加载 conf.d/*.conf（无 sites-enabled，本脚本已支持自动适配写入 conf.d）\n" "$(_audit_tag warn)"
                warn_cnt=$((warn_cnt + 1))
            else
                printf "  %b /etc/nginx/nginx.conf 未发现 sites-enabled 或 conf.d include 语句，写入的站点配置可能不会生效！\n" "$(_audit_tag conflict)"
                conflict_cnt=$((conflict_cnt + 1))
            fi
        fi
    else
        printf "  %b Nginx 尚未安装（干净状态）\n" "$(_audit_tag info)"
    fi

    # 检查同类竞争 Web 服务器
    local svc=""
    for svc in apache2 httpd caddy haproxy lighttpd openresty traefik; do
        if command -v "$svc" >/dev/null 2>&1 || systemctl list-unit-files "${svc}.service" 2>/dev/null | grep -q "^${svc}\.service"; then
            local st="已安装未运行"
            if systemctl is-active --quiet "$svc" 2>/dev/null; then
                st="正在运行！"
                printf "  %b 检测到同类 Web 服务: %s (%s，可能抢占 80/443 端口)\n" "$(_audit_tag conflict)" "$svc" "$st"
                conflict_cnt=$((conflict_cnt + 1))
                found_web_conflicts+=("$svc")
            else
                printf "  %b 检测到同类 Web 服务: %s (%s)\n" "$(_audit_tag warn)" "$svc" "$st"
                warn_cnt=$((warn_cnt + 1))
            fi
        fi
    done

    # ---------------- [2] SSL 证书工具（acme.sh / certbot） ----------------
    printf "\n${C_BOLD}[2/5] SSL 证书工具与续期冲突检测${C_RESET}\n"
    if [[ -x "$ACME_BIN" ]]; then
        found_acme_installed="true"
        local acme_ver acme_ca="默认"
        acme_ver="$("$ACME_BIN" --version 2>/dev/null | tail -n 1 || printf '?')"
        if [[ -r "${ACME_HOME}/account.conf" ]]; then
            acme_ca="$(grep -E '^(DEFAULT_ACME_SERVER|DEFAULT_CA)=' "${ACME_HOME}/account.conf" 2>/dev/null | tail -n 1 | cut -d= -f2- | tr -d "'\"")"
            acme_ca="${acme_ca:-未显式指定}"
        fi
        printf "  %b root 已安装 acme.sh (%s) | 默认 CA: %s\n" "$(_audit_tag ok)" "$acme_ver" "$acme_ca"
    else
        printf "  %b root 尚未安装 acme.sh（干净状态）\n" "$(_audit_tag info)"
    fi

    # 检查其他非 root 用户的 acme.sh
    local other_acme
    other_acme="$(find /home -maxdepth 3 -name 'acme.sh' -type f 2>/dev/null | head -n 5 || true)"
    if [[ -n "$other_acme" ]]; then
        printf "  %b 检测到非 root 目录下也存在 acme.sh（避免重复续期）:\n" "$(_audit_tag warn)"
        printf '%s\n' "$other_acme" | sed 's/^/           - /'
        warn_cnt=$((warn_cnt + 1))
    fi

    # 检查 certbot 共存
    if command -v certbot >/dev/null 2>&1 || [[ -d /etc/letsencrypt/live ]]; then
        local cb_ver cb_active="未启用定时续期"
        cb_ver="$(certbot --version 2>/dev/null || printf '存在目录 /etc/letsencrypt')"
        if systemctl is-active --quiet certbot.timer 2>/dev/null || [[ -f /etc/cron.d/certbot ]]; then
            cb_active="定时续期任务活跃"
            found_certbot_active="true"
            printf "  %b 检测到 Certbot (%s | %s)，若管理同一域名会与 acme.sh 争抢续期！\n" \
                "$(_audit_tag warn)" "$cb_ver" "$cb_active"
            warn_cnt=$((warn_cnt + 1))
        else
            printf "  %b 检测到 Certbot (%s | %s)\n" "$(_audit_tag info)" "$cb_ver" "$cb_active"
        fi
    fi

    # ---------------- [3] Docker 来源、版本与容器 ----------------
    printf "\n${C_BOLD}[3/5] Docker 来源、Compose 插件与容器检测${C_RESET}\n"
    if docker_is_installed; then
        local d_bin d_ver d_flavor="未知来源"
        d_bin="$(command -v docker)"
        d_ver="$(docker --version 2>/dev/null || printf '未知')"

        if [[ "$d_bin" == /snap/* ]] || (command -v snap >/dev/null 2>&1 && snap list docker >/dev/null 2>&1); then
            d_flavor="Snap 版 Docker (${d_bin})"
            found_docker_snap="true"
            printf "  %b %s | 来源: %s（与 apt/systemd 版 docker-ce 容易冲突）\n" "$(_audit_tag conflict)" "$d_ver" "$d_flavor"
            conflict_cnt=$((conflict_cnt + 1))
        elif dpkg -s docker-ce >/dev/null 2>&1; then
            d_flavor="官方 docker-ce"
            local dvers dinst dcand
            dvers="$(_apt_pkg_versions docker-ce)"
            dinst="${dvers%|*}"
            dcand="${dvers#*|}"
            if [[ "$dinst" != "(none)" && "$dcand" != "(none)" && "$dinst" != "$dcand" ]]; then
                printf "  %b %s | 来源: %s | 源有新版 (%s -> %s)\n" "$(_audit_tag warn)" "$d_ver" "$d_flavor" "$dinst" "$dcand"
                warn_cnt=$((warn_cnt + 1))
            else
                printf "  %b %s | 来源: %s | 已是当前源最新版\n" "$(_audit_tag ok)" "$d_ver" "$d_flavor"
            fi
        elif dpkg -s docker.io >/dev/null 2>&1 || dpkg -s podman-docker >/dev/null 2>&1; then
            d_flavor="系统旧包 (docker.io / podman-docker)"
            found_docker_legacy="true"
            printf "  %b %s | 来源: %s（非官方 docker-ce，可能版本偏旧或缺少 Compose v2）\n" \
                "$(_audit_tag warn)" "$d_ver" "$d_flavor"
            warn_cnt=$((warn_cnt + 1))
        else
            printf "  %b %s | 来源: 自定义/二进制安装 (%s)\n" "$(_audit_tag warn)" "$d_ver" "$d_bin"
            warn_cnt=$((warn_cnt + 1))
        fi

        # Compose v2 vs v1 检测
        if docker compose version >/dev/null 2>&1; then
            printf "  %b Compose 插件: %s\n" "$(_audit_tag ok)" "$(docker compose version 2>/dev/null)"
        else
            found_docker_no_compose="true"
            if command -v docker-compose >/dev/null 2>&1; then
                printf "  %b 仅发现旧版 docker-compose v1 (%s)，缺少新版 docker compose 插件\n" \
                    "$(_audit_tag warn)" "$(docker-compose --version 2>/dev/null || printf 'v1')"
            else
                printf "  %b 未安装 docker compose 插件\n" "$(_audit_tag warn)"
            fi
            warn_cnt=$((warn_cnt + 1))
        fi

        # APT 重复源检测
        if [[ -f /etc/apt/sources.list.d/docker.list && -f /etc/apt/sources.list.d/docker.sources ]]; then
            printf "  %b 同时存在旧 docker.list 与新 docker.sources，会导致 apt 报重复源警告\n" "$(_audit_tag warn)"
            warn_cnt=$((warn_cnt + 1))
        fi

        # 运行中的容器检测
        if systemctl is-active --quiet docker 2>/dev/null; then
            local running_list
            running_list="$(docker ps --format '{{.Names}} ({{.Image}})' 2>/dev/null || true)"
            if [[ -n "$running_list" ]]; then
                found_docker_running_cnt="$(printf '%s\n' "$running_list" | wc -l | tr -d ' ')"
                printf "  %b 当前有 %s 个正在运行的容器（切换/重装 Docker 会导致容器短暂中断）:\n" \
                    "$(_audit_tag warn)" "$found_docker_running_cnt"
                printf '%s\n' "$running_list" | head -n 8 | sed 's/^/           - /'
                warn_cnt=$((warn_cnt + 1))
            else
                printf "  %b 当前无运行中的 Docker 容器\n" "$(_audit_tag info)"
            fi
        fi
    else
        printf "  %b Docker 尚未安装（干净状态）\n" "$(_audit_tag info)"
    fi

    # ---------------- [4] 3x-ui / x-ui 与代理内核检测 ----------------
    printf "\n${C_BOLD}[4/5] 3x-ui / x-ui 与同类代理服务检测${C_RESET}\n"
    local host_xui="false"
    local docker_xui=""
    if xui_is_installed; then
        host_xui="true"
        local xui_ver="未知版本"
        if [[ -x "$XUI_BIN" ]]; then
            xui_ver="$("$XUI_BIN" -v 2>/dev/null | head -n 1 || printf '未知版本')"
        fi
        printf "  %b 宿主机已安装 x-ui/3x-ui (%s | 服务: %s)\n" \
            "$(_audit_tag ok)" "$xui_ver" "$(systemctl is-active x-ui 2>/dev/null || printf 'inactive')"
        if [[ -f /etc/x-ui/x-ui.db ]]; then
            found_xui_db="true"
            local db_sz
            db_sz="$(du -h /etc/x-ui/x-ui.db 2>/dev/null | awk '{print $1}')"
            printf "  %b 检测到现有面板数据库 /etc/x-ui/x-ui.db (%s)（重装/升级前脚本会自动备份）\n" \
                "$(_audit_tag info)" "${db_sz:-?}"
        fi
    else
        printf "  %b 宿主机尚未安装 3x-ui（干净状态）\n" "$(_audit_tag info)"
    fi

    # 检查 Docker 中是否已运行 3x-ui/x-ui 容器
    if docker_is_installed && systemctl is-active --quiet docker 2>/dev/null; then
        docker_xui="$(docker ps -a --format '{{.Names}} ({{.Image}}, {{.Status}})' 2>/dev/null | grep -iE '3x-ui|x-ui' || true)"
        if [[ -n "$docker_xui" ]]; then
            if [[ "$host_xui" == "true" ]]; then
                printf "  %b 同时存在宿主机 x-ui 与 Docker 版 3x-ui 容器，极易产生 443/面板端口冲突:\n" "$(_audit_tag conflict)"
                conflict_cnt=$((conflict_cnt + 1))
            else
                printf "  %b 检测到 Docker 中已运行 3x-ui/x-ui 容器，若再宿主机直装请注意端口冲突:\n" "$(_audit_tag warn)"
                warn_cnt=$((warn_cnt + 1))
            fi
            printf '%s\n' "$docker_xui" | sed 's/^/           - /'
        fi
    fi

    # 检查独立 xray / v2ray / sing-box 服务
    local psvc=""
    for psvc in xray v2ray sing-box; do
        if systemctl is-active --quiet "$psvc" 2>/dev/null; then
            printf "  %b 检测到独立代理服务正在运行: %s（可能与 3x-ui 争抢 443 端口）\n" "$(_audit_tag warn)" "$psvc"
            warn_cnt=$((warn_cnt + 1))
        fi
    done

    # ---------------- [5] 基础依赖工具 ----------------
    printf "\n${C_BOLD}[5/5] 基础工具状态概览${C_RESET}\n"
    local tool="" present_list="" missing_list=""
    for tool in curl socat crontab openssl dig ufw; do
        if command -v "$tool" >/dev/null 2>&1; then
            present_list+="${tool} "
        else
            missing_list+="${tool} "
        fi
    done
    printf "  已安装: ${C_GREEN}%s${C_RESET}\n" "${present_list:-无}"
    printf "  未安装: ${C_DIM}%s${C_RESET}\n" "${missing_list:-无}"

    # ---------------- 汇总与可选修复建议 ----------------
    printf "\n"
    hr_line
    if (( conflict_cnt == 0 && warn_cnt == 0 )); then
        log_ok "体检完成：未发现版本冲突或重复软件，环境非常干净，可直接部署！"
        return 0
    fi

    printf "${C_BOLD}体检汇总：发现 ${C_RED}%d 项冲突${C_RESET}${C_BOLD}，${C_YELLOW}%d 项注意${C_RESET}\n" "$conflict_cnt" "$warn_cnt"
    [[ "$interactive" != "true" ]] && return 0

    # 按实际发现的问题动态提供可选处理动作
    if ! prompt_yes_no "是否需要针对上述发现项进行交互式预处理？（选 n 仅查看报告，不改动任何文件）" "N"; then
        log_info "已保持现状，未对系统做任何改动。"
        return 0
    fi

    while true; do
        printf "\n${C_BOLD}--- 体检可选预处理菜单 ---${C_RESET}\n"
        printf "  1) 立即备份 3x-ui 数据库 (/etc/x-ui/x-ui.db -> /root/)%s\n" \
            "$([[ "$found_xui_db" == "true" ]] && printf ' [已检测到数据库]' || printf ' [当前无数据库]')"
        printf "  2) 停止并禁用冲突的同类 Web 服务%s\n" \
            "$([[ "${#found_web_conflicts[@]}" -gt 0 ]] && printf " [发现: %s]" "${found_web_conflicts[*]}" || printf ' [未发现运行中冲突]')"
        printf "  3) 停用 Certbot 定时续期（保留原证书，防与 acme.sh 争抢）%s\n" \
            "$([[ "$found_certbot_active" == "true" ]] && printf ' [发现活跃]' || printf ' [未发现活跃]')"
        printf "  4) 升级已有 acme.sh 到最新版本%s\n" \
            "$([[ "$found_acme_installed" == "true" ]] && printf ' [已安装]' || printf ' [未安装]')"
        printf "  5) 将旧版/缺插件 Docker 切换为官方 docker-ce + Compose%s\n" \
            "$([[ "$found_docker_legacy" == "true" || "$found_docker_no_compose" == "true" ]] && printf ' [建议处理]' || printf ' [可选]')"
        printf "  6) 清理重复的旧 /etc/apt/sources.list.d/docker.list\n"
        printf "  0) 完成预处理，返回上级菜单\n"

        local act=""
        prompt_input act "请选择预处理操作" "0" || return 0
        case "$act" in
            1)
                if [[ -f /etc/x-ui/x-ui.db ]]; then
                    backup_xui_database
                else
                    log_info "未找到 /etc/x-ui/x-ui.db，无需备份。"
                fi
                ;;
            2)
                if [[ "${#found_web_conflicts[@]}" -eq 0 ]]; then
                    log_info "当前没有运行中的同类 Web 冲突服务。"
                else
                    local w=""
                    for w in "${found_web_conflicts[@]}"; do
                        if prompt_yes_no "是否停止并禁用 ${w}.service？" "Y"; then
                            systemctl stop "$w" 2>/dev/null || true
                            systemctl disable "$w" 2>/dev/null || true
                            log_ok "已停止并禁用 ${w}。"
                        fi
                    done
                fi
                ;;
            3)
                if [[ "$found_certbot_active" != "true" ]]; then
                    log_info "未检测到活跃的 Certbot 定时任务。"
                elif prompt_yes_no "确认停用 certbot.timer 并禁用 /etc/cron.d/certbot？（不会删除原证书）" "Y"; then
                    systemctl stop certbot.timer 2>/dev/null || true
                    systemctl disable certbot.timer 2>/dev/null || true
                    [[ -f /etc/cron.d/certbot ]] && mv -f /etc/cron.d/certbot /etc/cron.d/certbot.disabled 2>/dev/null || true
                    log_ok "已停用 Certbot 自动续期任务，避免与 acme.sh 冲突。"
                fi
                ;;
            4)
                if [[ -x "$ACME_BIN" ]]; then
                    "$ACME_BIN" --upgrade >>"$LOG_FILE" 2>&1 && log_ok "acme.sh 已升级至最新版。" || log_err "acme.sh 升级失败，请看日志。"
                else
                    log_info "acme.sh 尚未安装。"
                fi
                ;;
            5)
                if [[ "$found_docker_snap" == "true" ]]; then
                    log_warn "检测到 Snap 版 Docker，建议先手动执行 'snap remove docker' 确认无业务数据丢失后再安装官方 docker-ce。"
                else
                    if (( found_docker_running_cnt > 0 )); then
                        log_warn "警告：当前有 ${found_docker_running_cnt} 个运行中的容器，切换/重装 Docker 会短暂重启这些容器！"
                    fi
                    if prompt_yes_no "确认清理旧版 Docker 包并安装官方 docker-ce + Compose 插件？" "N"; then
                        install_docker_module
                    fi
                fi
                ;;
            6)
                if [[ -f /etc/apt/sources.list.d/docker.list && -f /etc/apt/sources.list.d/docker.sources ]]; then
                    rm -f /etc/apt/sources.list.d/docker.list
                    log_ok "已删除重复的旧版 /etc/apt/sources.list.d/docker.list。"
                else
                    log_info "未检测到重复的 docker.list 文件。"
                fi
                ;;
            0|q|Q)
                return 0
                ;;
            *)
                log_warn "无效选项。"
                ;;
        esac
    done
}

# ----------------------------- 一键部署流程 -----------------------------
NEW_DOMAIN_RESULT=""

prompt_and_validate_domain_to_var() {
    local initial="${1:-}"
    local default_val="${2:-}"
    local prompt_label="${3:-请输入要部署的域名（例如 www4.example.com，输入 0 或 q 返回）}"
    local candidate="$initial"
    NEW_DOMAIN_RESULT=""

    while true; do
        if [[ -z "$candidate" ]]; then
            local input_rc=0
            prompt_input candidate "$prompt_label" "$default_val" || input_rc=$?
            if [[ "$input_rc" -ne 0 ]] || is_cancel_input "$candidate" || [[ -z "$candidate" ]]; then
                log_info "已取消输入，返回上级菜单。"
                return 1
            fi
        fi
        candidate="$(sanitize_domain "$candidate")"
        if ! validate_domain_format "$candidate"; then
            log_err "域名格式无效: '${candidate}'（请输入合法域名，不含 http://、路径或 IP；输入 0 或 q 可返回）。"
            candidate=""
            continue
        fi

        local dns_rc=0
        check_domain_dns_interactive "$candidate" || dns_rc=$?
        if [[ "$dns_rc" -eq 0 ]]; then
            NEW_DOMAIN_RESULT="$candidate"
            return 0
        elif [[ "$dns_rc" -eq 2 ]]; then
            candidate=""
            continue
        else
            return 1
        fi
    done
}

prompt_and_validate_domain() {
    local initial="${1:-}"
    prompt_and_validate_domain_to_var "$initial" "$DOMAIN" "请输入要部署的域名（例如 www4.example.com，输入 0 或 q 返回）" || return 1
    DOMAIN="$NEW_DOMAIN_RESULT"
    return 0
}

# ----------------------------- 域名与端口修改（事务化 + 零浪费） -----------------------------
sync_xui_panel_cert_to_domain() {
    local d="$1"
    local fullchain="${CERT_BASE_DIR}/${d}/fullchain.pem"
    local privkey="${CERT_BASE_DIR}/${d}/privkey.pem"

    xui_is_installed || return 0
    [[ -s "$fullchain" && -s "$privkey" ]] || return 1

    printf "\n${C_CYAN}检测到本机已安装 3x-ui 面板。${C_RESET}\n"
    if prompt_yes_no "是否将 3x-ui 面板 HTTPS 证书路径同步更新为新域名 (${d}) 并重启 x-ui？" "Y"; then
        local rc=0
        if [[ -x "$XUI_BIN" ]]; then
            "$XUI_BIN" cert -webCert "$fullchain" -webCertKey "$privkey" >>"$LOG_FILE" 2>&1 || rc=$?
        elif command -v x-ui >/dev/null 2>&1; then
            x-ui cert -webCert "$fullchain" -webCertKey "$privkey" >>"$LOG_FILE" 2>&1 || rc=$?
        else
            rc=1
        fi
        if [[ "$rc" -eq 0 ]]; then
            systemctl restart x-ui >>"$LOG_FILE" 2>&1 || true
            log_ok "3x-ui 面板证书已同步为 ${fullchain} 并已重启服务。"
        else
            log_warn "自动同步 3x-ui 面板证书未成功，请稍后进入面板手动更新证书路径。"
        fi
    fi
    log_warn "提醒：若你的 3x-ui 入站节点 (Inbound) 中手工填写了旧证书路径，请登录面板同步改为 ${fullchain}。"
}

_handle_old_domain_after_switch() {
    local old_d="$1"
    local new_d="$2"

    [[ -z "$old_d" || "$old_d" == "$new_d" ]] && return 0

    printf "\n${C_BOLD}新域名 (${new_d}) 已切换生效！请选择如何处理旧域名 (${old_d})：${C_RESET}\n"
    printf "  1) 停用并归档旧域名（推荐）：关闭旧站 Nginx、停止旧域名自动续期，保留网页与旧证书文件\n"
    printf "     ${C_DIM}→ 好处：避免 cron 反复报错；若 3x-ui 节点还没改路径不断连；以后切回还能复用未过期证书${C_RESET}\n"
    printf "  2) 彻底清理旧域名：删除旧站配置、停止续期并删除旧证书缓存（可选先打包备份）\n"
    printf "     ${C_DIM}→ 注意：若 3x-ui 入站节点仍在引用 /root/cert/%s/，请先去面板改完再清理${C_RESET}\n" "$old_d"
    printf "  3) 共存保留旧域名（多域名过渡期）：旧站点与自动续期均保持运行，仅主管理域名切到新域名\n"

    local choice=""
    prompt_input choice "请选择旧域名处理方式" "1" || return 0
    case "$choice" in
        1)
            rm -f "/etc/nginx/sites-enabled/${old_d}" "/etc/nginx/conf.d/${old_d}.conf"
            nginx -t >>"$LOG_FILE" 2>&1 && systemctl reload nginx >>"$LOG_FILE" 2>&1 || true
            log_ok "已禁用旧域名 Nginx 站点 (${old_d})。"

            if [[ -x "$ACME_BIN" ]]; then
                "$ACME_BIN" --remove -d "$old_d" >>"$LOG_FILE" 2>&1 || true
                "$ACME_BIN" --remove -d "$old_d" --ecc >>"$LOG_FILE" 2>&1 || true
                log_ok "已从 acme.sh 自动续期列表中移除旧域名 (${old_d})，避免定时续期报错。"
            fi
            log_ok "已保留旧域名网页 (${WEB_BASE_DIR}/${old_d}) 与旧证书 (${CERT_BASE_DIR}/${old_d})。"
            ;;
        2)
            if prompt_yes_no "清理前是否先将旧域名 (${old_d}) 的网页与证书打包备份到 /root/ ？" "Y"; then
                local bak="/root/old-domain-backup-${old_d}-$(date '+%Y%m%d%H%M%S').tar.gz"
                local items=()
                [[ -d "${WEB_BASE_DIR}/${old_d}" ]] && items+=("${WEB_BASE_DIR}/${old_d}")
                [[ -d "${CERT_BASE_DIR}/${old_d}" ]] && items+=("${CERT_BASE_DIR}/${old_d}")
                [[ -f "/etc/nginx/sites-available/${old_d}" ]] && items+=("/etc/nginx/sites-available/${old_d}")
                if [[ "${#items[@]}" -gt 0 ]]; then
                    tar -czf "$bak" "${items[@]}" 2>/dev/null && log_ok "旧域名已备份至: ${bak}"
                fi
            fi

            rm -f "/etc/nginx/sites-enabled/${old_d}" "/etc/nginx/sites-available/${old_d}" "/etc/nginx/conf.d/${old_d}.conf"
            nginx -t >>"$LOG_FILE" 2>&1 && systemctl reload nginx >>"$LOG_FILE" 2>&1 || true
            log_ok "已删除旧域名 Nginx 配置。"

            if [[ -x "$ACME_BIN" ]]; then
                "$ACME_BIN" --remove -d "$old_d" >>"$LOG_FILE" 2>&1 || true
                "$ACME_BIN" --remove -d "$old_d" --ecc >>"$LOG_FILE" 2>&1 || true
            fi
            rm -rf "${ACME_HOME:?}/${old_d}" "${ACME_HOME:?}/${old_d}_ecc"
            rm -rf "${CERT_BASE_DIR:?}/${old_d}"
            log_ok "已清理旧域名 acme.sh 缓存与证书目录。"

            if [[ -d "${WEB_BASE_DIR}/${old_d}" ]]; then
                if prompt_yes_no "是否同时删除旧网站目录 ${WEB_BASE_DIR}/${old_d}？" "N"; then
                    rm -rf "${WEB_BASE_DIR:?}/${old_d}"
                    log_ok "已删除旧网站目录: ${WEB_BASE_DIR}/${old_d}"
                else
                    log_ok "已保留旧网站目录: ${WEB_BASE_DIR}/${old_d}"
                fi
            fi
            ;;
        3)
            log_ok "旧域名 (${old_d}) 保持运行并与新域名 (${new_d}) 通过 Nginx SNI 共存。"
            ;;
        *)
            log_warn "输入无效，已默认采用「共存保留」策略（未删除旧域名任何文件）。"
            ;;
    esac
}

change_domain_flow() {
    local arg_new_domain="${1:-}"
    load_config
    detect_ipv6

    if ! nginx_is_installed; then
        log_err "Nginx 尚未安装，请先执行「一键检查与完整部署」。"
        return 1
    fi

    local old_domain="$DOMAIN"
    log_step "安全修改站点域名（事务化切换 + 防重复签发证书）"
    [[ -n "$old_domain" ]] && log_info "当前运行域名: ${old_domain}（新域名完全就绪前不会影响旧域名运行）"

    # 1. 输入并验证新域名（不提前修改全局 DOMAIN）
    prompt_and_validate_domain_to_var "$arg_new_domain" "" "请输入新域名（例如 new.example.com，输入 0/q 或直接回车返回）" || return 1
    local new_domain="$NEW_DOMAIN_RESULT"

    if [[ -n "$old_domain" && "$new_domain" == "$old_domain" ]]; then
        log_warn "新域名与当前域名相同 (${new_domain})，无需更换。"
        return 0
    fi

    check_ufw_firewall

    # 2. 网站目录处理（支持迁移旧域名网页，保留新目录已有首页）
    local new_webroot="${WEB_BASE_DIR}/${new_domain}"
    mkdir -p "${new_webroot}/.well-known/acme-challenge"
    if [[ -f "${new_webroot}/index.html" ]]; then
        log_ok "检测到新域名目录已有 ${new_webroot}/index.html，自动保留不覆盖。"
    elif [[ -n "$old_domain" && -d "${WEB_BASE_DIR}/${old_domain}" ]]; then
        if prompt_yes_no "是否将旧域名 (${old_domain}) 的网页文件复制到新域名目录（排除 .well-known）？" "Y"; then
            (
                cd "${WEB_BASE_DIR}/${old_domain}" 2>/dev/null || exit 1
                tar --exclude='.well-known' -cf - . 2>/dev/null | tar -xf - -C "$new_webroot" 2>/dev/null
            ) && log_ok "已将旧域名网页内容复制至 ${new_webroot}。" || {
                log_warn "复制旧站点内容时遇到异常，改为生成默认首页。"
                setup_site_files "$new_domain" "false"
            }
        else
            setup_site_files "$new_domain" "false"
        fi
    else
        setup_site_files "$new_domain" "false"
    fi

    # 记录切换前新域名是否已有独立 Nginx 配置（决定失败回滚时是否删除）
    local had_new_nginx_before="false"
    if [[ -f "/etc/nginx/sites-available/${new_domain}" || -f "/etc/nginx/conf.d/${new_domain}.conf" ]]; then
        had_new_nginx_before="true"
    fi

    _rollback_new_domain_attempt() {
        log_warn "新域名 (${new_domain}) 配置未完成，正在回滚临时改动，保持旧域名 (${old_domain:-无}) 不受影响..."
        if [[ "$had_new_nginx_before" == "false" ]]; then
            rm -f "/etc/nginx/sites-enabled/${new_domain}" "/etc/nginx/sites-available/${new_domain}" "/etc/nginx/conf.d/${new_domain}.conf"
        fi
        nginx -t >/dev/null 2>&1 && systemctl reload nginx >/dev/null 2>&1 || true
        log_info "已安全回滚，当前配置仍保持为: ${old_domain:-未配置}"
    }

    # 3. 写入新域名 80 端口配置（旧域名同时不受影响）
    log_step "为新域名 (${new_domain}) 准备 Nginx 80 端口配置"
    if ! write_nginx_http_config "$new_domain"; then
        _rollback_new_domain_attempt
        return 1
    fi

    # 4. 为新域名获取证书（自动走 L1 本地复用 -> L2 acme缓存复用 -> L3 限频守卫与签发）
    log_step "为新域名 (${new_domain}) 检查/复用或签发 SSL 证书"
    if ! issue_and_install_cert "$new_domain" "false"; then
        _rollback_new_domain_attempt
        return 1
    fi

    # 5. 写入新域名完整配置（80 + 127.0.0.1:<FALLBACK_PORT>）
    log_step "为新域名 (${new_domain}) 启用完整 HTTPS 回落配置 (127.0.0.1:${FALLBACK_PORT})"
    if ! write_nginx_full_config "$new_domain" "$FALLBACK_PORT"; then
        _rollback_new_domain_attempt
        return 1
    fi

    # 6. 新域名已全部验证通过，正式提交配置
    DOMAIN="$new_domain"
    [[ -z "$EMAIL" ]] && EMAIL="admin@${new_domain}"
    save_config
    log_ok "主管理域名已成功切换为: ${DOMAIN}"

    # 7. 优先同步 3x-ui 面板证书（防止后续删旧证书导致 3x-ui 启动报错）
    sync_xui_panel_cert_to_domain "$new_domain"

    # 8. 妥善处理旧域名
    _handle_old_domain_after_switch "$old_domain" "$new_domain"

    print_xui_integration_info
    return 0
}

change_fallback_port_flow() {
    local arg_port="${1:-}"
    load_config

    log_step "修改 Nginx 本地 HTTPS 回落端口（不重新申请证书）"
    log_info "当前回落端口: 127.0.0.1:${FALLBACK_PORT}（注：HTTP 80 为 Let's Encrypt 固定验证端口，无需也不能改）"

    local old_port="$FALLBACK_PORT"
    local xui_port
    xui_port="$(get_xui_panel_port || true)"
    local new_port="$arg_port"

    while true; do
        if [[ -z "$new_port" ]]; then
            local suggested
            suggested="$(find_next_free_port "$((old_port + 1))")"
            local input_rc=0
            prompt_input new_port "请输入新的本地回落端口 (1024-65535，推荐 ${suggested}，输入 0/q 返回)" "$old_port" || input_rc=$?
            if [[ "$input_rc" -ne 0 ]] || is_cancel_input "$new_port"; then
                log_info "已取消修改回落端口，返回上级菜单。"
                return 0
            fi
        fi

        if [[ "$new_port" == "$old_port" ]]; then
            log_info "新端口与当前回落端口相同 (${old_port})，未作修改。"
            return 0
        fi
        if ! is_valid_custom_port "$new_port"; then
            log_err "端口无效: '${new_port}'（需在 1024-65535 之间且不能为 80/443）。"
            new_port=""
            continue
        fi
        if is_ssh_port "$new_port"; then
            log_err "端口 ${new_port} 是当前 SSH 端口，禁止占用！"
            new_port=""
            continue
        fi
        if [[ -n "$xui_port" && "$new_port" == "$xui_port" ]]; then
            log_err "端口 ${new_port} 当前被 3x-ui 面板使用，请换一个端口。"
            new_port=""
            continue
        fi

        local listeners
        listeners="$(get_port_listeners "$new_port")"
        if [[ -n "$listeners" ]]; then
            log_warn "端口 ${new_port} 已被占用: $(port_summary "$new_port")"
            new_port=""
            continue
        fi
        break
    done

    FALLBACK_PORT="$new_port"
    if nginx_is_installed && [[ -n "$DOMAIN" && -s "${CERT_BASE_DIR}/${DOMAIN}/fullchain.pem" ]]; then
        if ! write_nginx_full_config "$DOMAIN" "$new_port"; then
            log_err "应用新回落端口 ${new_port} 失败，已自动恢复原端口 ${old_port}。"
            FALLBACK_PORT="$old_port"
            write_nginx_full_config "$DOMAIN" "$old_port" >/dev/null 2>&1 || true
            return 1
        fi
        save_config
        log_ok "Nginx 本地回落端口已从 ${old_port} 切换为 ${new_port}（零证书消耗）。"
        printf "\n${C_YELLOW}[重要提醒] 请登录 3x-ui 面板，将入站节点的 Fallback 回落目标从 127.0.0.1:%s 修改为 127.0.0.1:%s！${C_RESET}\n" "$old_port" "$new_port"
    else
        save_config
        log_ok "已保存新的回落端口 ${new_port}（待站点证书部署完成后生效）。"
    fi
}

change_xui_panel_port_flow() {
    local arg_port="${1:-}"
    load_config

    if ! xui_is_installed; then
        log_err "3x-ui 面板尚未安装，请先安装 3x-ui。"
        return 1
    fi

    log_step "修改 3x-ui 面板后台访问端口"
    local old_port
    old_port="$(get_xui_panel_port || true)"
    printf "  当前 3x-ui 面板端口: %s\n" "${old_port:-未能自动读取}"

    local new_port="$arg_port"
    while true; do
        if [[ -z "$new_port" ]]; then
            local suggested
            suggested="$(find_next_free_port 2053)"
            local input_rc=0
            prompt_input new_port "请输入新的 3x-ui 面板端口 (1024-65535，例如 ${suggested}，输入 0/q 或直接回车返回)" "" || input_rc=$?
            if [[ "$input_rc" -ne 0 ]] || [[ -z "$new_port" ]] || is_cancel_input "$new_port"; then
                log_info "已取消修改面板端口，返回上级菜单。"
                return 0
            fi
        fi

        if [[ -n "$old_port" && "$new_port" == "$old_port" ]]; then
            log_info "新端口与当前面板端口相同 (${old_port})，未作修改。"
            return 0
        fi
        if ! is_valid_custom_port "$new_port"; then
            log_err "端口无效: '${new_port}'（需在 1024-65535 之间且不能为 80/443）。"
            new_port=""
            continue
        fi
        if is_ssh_port "$new_port"; then
            log_err "端口 ${new_port} 是当前 SSH 端口，禁止占用！"
            new_port=""
            continue
        fi
        if [[ "$new_port" == "$FALLBACK_PORT" ]]; then
            log_err "端口 ${new_port} 与 Nginx 回落端口冲突，请更换其他端口。"
            new_port=""
            continue
        fi
        if [[ -n "$(get_port_listeners "$new_port")" ]]; then
            log_warn "端口 ${new_port} 已被占用: $(port_summary "$new_port")"
            new_port=""
            continue
        fi
        break
    done

    local rc=0
    if [[ -x "$XUI_BIN" ]]; then
        "$XUI_BIN" setting -port "$new_port" >>"$LOG_FILE" 2>&1 || rc=$?
    elif command -v x-ui >/dev/null 2>&1; then
        x-ui setting -port "$new_port" >>"$LOG_FILE" 2>&1 || rc=$?
    else
        rc=1
    fi

    if [[ "$rc" -ne 0 ]]; then
        log_err "修改 3x-ui 面板端口失败，可尝试通过原生 'x-ui' 菜单修改。"
        return 1
    fi

    systemctl restart x-ui >>"$LOG_FILE" 2>&1 || true
    sleep 2
    if [[ -n "$(get_port_listeners "$new_port")" ]]; then
        log_ok "3x-ui 面板端口已成功修改为 ${new_port} 并已开始监听！"
    else
        log_warn "端口已写入配置，但暂未检测到 ${new_port} 监听，请检查 systemctl status x-ui。"
    fi

    # UFW 联动放行新端口
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
        if prompt_yes_no "检测到 UFW 已启用，是否立即放行新面板端口 ${new_port}/tcp？" "Y"; then
            ufw allow "${new_port}/tcp" >>"$LOG_FILE" 2>&1 && log_ok "UFW 已放行 ${new_port}/tcp。"
            if [[ -n "$old_port" && "$old_port" != "80" && "$old_port" != "443" ]] && ! is_ssh_port "$old_port"; then
                if prompt_yes_no "是否从 UFW 移除旧面板端口 ${old_port}/tcp 的放行规则？" "N"; then
                    ufw delete allow "${old_port}/tcp" >>"$LOG_FILE" 2>&1 || true
                    log_ok "已尝试移除 UFW 规则 ${old_port}/tcp。"
                fi
            fi
        fi
    else
        log_warn "若使用云厂商安全组，请记得在控制台放行新端口 TCP ${new_port}！"
    fi
}

run_full_deploy() {
    local arg_domain="${1:-}"
    load_config
    detect_ipv6

    log_step "开始一键检查与完整部署"

    # 1. 输入并检测域名
    prompt_and_validate_domain "$arg_domain" || return 1

    # 2. 邮箱（用于 Let's Encrypt 账户与到期提醒）
    local default_mail="${EMAIL:-admin@${DOMAIN}}"
    local mail_in=""
    prompt_input mail_in "请输入证书通知邮箱（直接回车使用默认，输入 0/q 取消部署）" "$default_mail" || return 1
    is_cancel_input "$mail_in" && { log_info "已取消部署，返回菜单。"; return 0; }
    EMAIL="${mail_in:-$default_mail}"

    # 3. 本地回落端口确认
    local input_port=""
    prompt_input input_port "请输入 Nginx 本地 HTTPS 回落端口（留空 443 给 3x-ui，输入 0/q 取消部署）" "$FALLBACK_PORT" || return 1
    is_cancel_input "$input_port" && { log_info "已取消部署，返回菜单。"; return 0; }
    if [[ "$input_port" =~ ^[0-9]+$ ]] && (( input_port >= 1024 && input_port <= 65535 )) && [[ "$input_port" != "80" && "$input_port" != "443" ]]; then
        FALLBACK_PORT="$input_port"
    else
        log_warn "输入端口无效，保持默认: ${FALLBACK_PORT}"
    fi

    # 4. Docker 是否在本次一键部署中安装（默认勾选，可跳过）
    if docker_is_installed; then
        log_ok "检测到 Docker 已安装，本次将自动跳过重复安装。"
        ENABLE_DOCKER="true"
    else
        if prompt_yes_no "是否同时安装 Docker 与 Compose 插件？" "Y"; then
            ENABLE_DOCKER="true"
        else
            ENABLE_DOCKER="false"
            log_info "已选择跳过 Docker（日后可随时在「模块管理」中单装）。"
        fi
    fi

    # 5. 是否最后运行 3x-ui 安装
    local install_xui_now="true"
    if xui_is_installed; then
        if ! prompt_yes_no "检测到 3x-ui 已安装，是否仍要在最后运行 3x-ui 安装/升级脚本？" "N"; then
            install_xui_now="false"
        fi
    else
        if ! prompt_yes_no "是否在最后运行 3x-ui 官方安装脚本？" "Y"; then
            install_xui_now="false"
        fi
    fi

    printf "\n${C_BOLD}部署确认摘要：${C_RESET}\n"
    printf "  域名         : %s\n" "$DOMAIN"
    printf "  证书邮箱     : %s\n" "$EMAIL"
    printf "  本地回落地址 : 127.0.0.1:%s\n" "$FALLBACK_PORT"
    printf "  安装 Docker  : %s\n" "$([[ "$ENABLE_DOCKER" == "true" ]] && printf '是' || printf '否（跳过）')"
    printf "  安装 3x-ui   : %s\n" "$([[ "$install_xui_now" == "true" ]] && printf '是' || printf '否（跳过）')"
    printf "  续期联动策略 : 重载 Nginx + 检测并重启 x-ui\n"
    printf "  已有首页策略 : 保留不覆盖\n\n"

    prompt_yes_no "确认开始执行部署？" "Y" || return 0
    save_config

    # 执行前防火墙检查
    check_ufw_firewall

    # 步骤 1: Nginx 与工具
    install_base_tools || return 1

    # 步骤 2: 建站与 80 配置
    log_step "配置伪装站点目录与 Nginx 80 端口"
    setup_site_files "$DOMAIN" "false"
    write_nginx_http_config "$DOMAIN" || return 1

    # 步骤 3 & 4: acme.sh 签发、安装证书与自动续期
    log_step "签发并安装 SSL 证书（自动续期 + 联动重载）"
    issue_and_install_cert "$DOMAIN" "false" || return 1

    # 步骤 5: 写入完整 Nginx 配置（80 + 127.0.0.1:<FALLBACK_PORT>）
    log_step "写入完整 Nginx 配置 (80 + 127.0.0.1:${FALLBACK_PORT} SSL)"
    write_nginx_full_config "$DOMAIN" "$FALLBACK_PORT" || return 1

    # 步骤 6: Docker（可选，默认勾选）
    if [[ "$ENABLE_DOCKER" == "true" ]]; then
        if docker_is_installed; then
            systemctl enable --now docker >>"$LOG_FILE" 2>&1 || true
            log_ok "Docker 已就绪，跳过重复安装。"
        else
            install_docker_module || log_warn "Docker 安装失败，不影响前置网站与 3x-ui，可稍后在菜单重试。"
        fi
    fi

    # 步骤 7: 3x-ui
    if [[ "$install_xui_now" == "true" ]]; then
        install_xui_module || log_warn "3x-ui 安装未完全成功，可稍后在「模块管理」中重试。"
    else
        print_xui_integration_info
    fi

    log_ok "部署流程全部执行完成！"
    print_shortcut_banner
}

# ----------------------------- 各模块单独卸载与更新 -----------------------------
uninstall_nginx_module() {
    local keep_web="${1:-ask}"
    log_step "卸载 Nginx 与站点配置"
    if [[ "$keep_web" == "ask" && -n "$DOMAIN" && -d "${WEB_BASE_DIR}/${DOMAIN}" ]]; then
        if prompt_yes_no "是否保留网站文件目录 ${WEB_BASE_DIR}/${DOMAIN}？" "Y"; then
            keep_web="yes"
        else
            keep_web="no"
        fi
    fi

    systemctl stop nginx 2>/dev/null || true
    systemctl disable nginx 2>/dev/null || true

    if [[ -n "$DOMAIN" ]]; then
        rm -f "/etc/nginx/sites-enabled/${DOMAIN}" \
              "/etc/nginx/sites-available/${DOMAIN}" \
              "/etc/nginx/sites-available/${DOMAIN}.vps-deploy.bak" \
              "/etc/nginx/conf.d/${DOMAIN}.conf" \
              "/etc/nginx/conf.d/${DOMAIN}.conf.vps-deploy.bak"
    fi

    # 逐包过滤已安装项后 purge，兼容 Debian/Ubuntu 及 nginx.org 各种拆分包
    apt_safe_purge_installed nginx nginx-common nginx-core nginx-full nginx-light nginx-extras

    if [[ "$keep_web" == "no" && -n "$DOMAIN" && -d "${WEB_BASE_DIR}/${DOMAIN}" ]]; then
        rm -rf "${WEB_BASE_DIR:?}/${DOMAIN}"
        log_info "已删除网站目录: ${WEB_BASE_DIR}/${DOMAIN}"
    elif [[ -n "$DOMAIN" && -d "${WEB_BASE_DIR}/${DOMAIN}" ]]; then
        log_ok "已保留网站目录: ${WEB_BASE_DIR}/${DOMAIN}"
    fi

    if nginx_is_installed; then
        log_warn "检测到系统中仍存在非 APT 安装的 nginx ($(command -v nginx))，请按原安装方式手动清理。"
    else
        log_ok "Nginx 模块卸载验证通过（已彻底移除）。"
    fi
}

_remove_acme_crontab_lines() {
    local current_cron=""
    current_cron="$(crontab -l 2>/dev/null || true)"
    [[ -z "$current_cron" ]] && return 0
    if ! printf '%s\n' "$current_cron" | grep -q 'acme\.sh'; then
        return 0
    fi
    local remaining=""
    remaining="$(printf '%s\n' "$current_cron" | grep -v 'acme\.sh' || true)"
    if [[ -z "${remaining//[[:space:]]/}" ]]; then
        crontab -r 2>/dev/null || true
    else
        printf '%s\n' "$remaining" | crontab - 2>/dev/null || true
    fi
}

uninstall_cert_module() {
    local backup_cert="${1:-ask}"
    local mode="${2:-standalone}" # standalone | full
    log_step "卸载 SSL 证书与 acme.sh"

    if [[ -n "$DOMAIN" && -d "${CERT_BASE_DIR}/${DOMAIN}" ]]; then
        if [[ "$backup_cert" == "ask" ]]; then
            prompt_yes_no "卸载前是否先备份证书目录到 /root/ ？" "Y" && backup_cert="yes" || backup_cert="no"
        fi
        if [[ "$backup_cert" == "yes" ]]; then
            local bak="/root/cert-backup-${DOMAIN}-$(date '+%Y%m%d%H%M%S').tar.gz"
            tar -czf "$bak" -C "$CERT_BASE_DIR" "$DOMAIN" 2>/dev/null && log_ok "证书已备份至: ${bak}"
        fi
    fi

    # 若是单独卸载证书且 Nginx 仍在运行，先把站点配置降级为纯 HTTP 80，防止删除证书后 Nginx 无法重载/启动
    if [[ "$mode" == "standalone" ]] && nginx_is_installed && [[ -n "$DOMAIN" ]]; then
        if [[ -f "/etc/nginx/sites-available/${DOMAIN}" || -f "/etc/nginx/conf.d/${DOMAIN}.conf" ]]; then
            log_info "检测到 Nginx 仍在运行，正在将 ${DOMAIN} 站点临时降级为仅 80 端口（防止删证后 Nginx 报错）..."
            write_nginx_http_config "$DOMAIN" || true
        fi
    fi

    if [[ -x "$ACME_BIN" ]]; then
        "$ACME_BIN" --uninstall >>"$LOG_FILE" 2>&1 || true
    fi
    rm -rf "$ACME_HOME"
    rm -f "$CERT_RELOAD_HOOK"

    # 安全清理 crontab 中的 acme.sh 行（支持清空仅剩 acme 行的 crontab）
    _remove_acme_crontab_lines

    if [[ -n "$DOMAIN" && -d "${CERT_BASE_DIR}/${DOMAIN}" ]]; then
        rm -rf "${CERT_BASE_DIR:?}/${DOMAIN}"
    fi
    rmdir "$CERT_BASE_DIR" 2>/dev/null || true

    if [[ ! -d "$ACME_HOME" ]] && ! crontab -l 2>/dev/null | grep -q 'acme\.sh'; then
        log_ok "acme.sh、定时续期与当前域名证书已清理完成。"
    else
        log_warn "部分 acme.sh 残留未完全清理，请检查 ${ACME_HOME} 与 crontab -l。"
    fi
}

uninstall_docker_module() {
    local purge_data="${1:-ask}"
    log_step "卸载 Docker 与 Compose 插件"
    if [[ "$purge_data" == "ask" ]]; then
        if prompt_yes_no "是否同时删除 Docker 镜像/容器/数据卷 (/var/lib/docker)？" "N"; then
            purge_data="yes"
        else
            purge_data="no"
        fi
    fi

    systemctl stop docker docker.socket containerd 2>/dev/null || true
    systemctl disable docker docker.socket containerd 2>/dev/null || true

    # 仅卸载本机实际存在的包（兼容官方 docker-ce 与系统 docker.io/podman-docker）
    apt_safe_purge_installed \
        docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras \
        docker.io docker-compose docker-compose-v2 podman-docker

    rm -f /etc/apt/sources.list.d/docker.sources /etc/apt/sources.list.d/docker.list /etc/apt/keyrings/docker.asc
    systemctl daemon-reload 2>/dev/null || true

    if [[ "$purge_data" == "yes" ]]; then
        rm -rf /var/lib/docker /var/lib/containerd /etc/docker
        log_info "已清理 Docker 数据目录 (/var/lib/docker)。"
    else
        log_ok "已保留 Docker 数据目录 (/var/lib/docker)。"
    fi

    if docker_is_installed; then
        log_warn "检测到系统中仍存在非 APT 安装的 docker ($(command -v docker)，可能是 Snap/二进制版)，请手动清理。"
    else
        log_ok "Docker 模块卸载验证通过（已彻底移除）。"
    fi
}

uninstall_xui_module() {
    local backup_db="${1:-ask}"
    log_step "卸载 3x-ui 面板"

    if [[ -f /etc/x-ui/x-ui.db ]]; then
        if [[ "$backup_db" == "ask" ]]; then
            prompt_yes_no "卸载前是否先备份 3x-ui 数据库 (/etc/x-ui/x-ui.db -> /root/)？" "Y" && backup_xui_database
        elif [[ "$backup_db" == "yes" ]]; then
            backup_xui_database
        fi
    fi

    systemctl stop x-ui 2>/dev/null || true
    systemctl disable x-ui 2>/dev/null || true
    # 确保由 x-ui 拉起的 xray 子进程也完全退出以释放 443 等端口
    pkill -f '/usr/local/x-ui/bin/xray' 2>/dev/null || true
    sleep 1

    rm -f /etc/systemd/system/x-ui.service /lib/systemd/system/x-ui.service /usr/lib/systemd/system/x-ui.service
    systemctl daemon-reload 2>/dev/null || true
    systemctl reset-failed 2>/dev/null || true
    rm -rf /etc/x-ui /usr/local/x-ui /usr/bin/x-ui /usr/local/bin/x-ui

    if ! xui_is_installed && ! systemctl is-active --quiet x-ui 2>/dev/null; then
        log_ok "3x-ui 面板卸载验证通过（服务与文件已彻底清除）。"
    else
        log_warn "检测到 3x-ui 仍有残留文件，请检查 /usr/local/x-ui 与 systemctl status x-ui。"
    fi
}

# ----------------------------- 软件更新中心 -----------------------------
update_nginx_module() {
    if ! nginx_is_installed; then
        log_warn "Nginx 未安装，跳过更新。"
        return 0
    fi
    log_step "更新 Nginx 与基础工具"
    apt_safe_update || return 1
    apt_safe_install --only-upgrade nginx curl socat cron ca-certificates openssl || return 1
    nginx -t >>"$LOG_FILE" 2>&1 && systemctl reload nginx >>"$LOG_FILE" 2>&1 || true
    log_ok "Nginx 当前版本: $(nginx_version)"
}

update_cert_module() {
    if [[ ! -x "$ACME_BIN" ]]; then
        log_warn "acme.sh 未安装，跳过更新。"
        return 0
    fi
    log_step "升级 acme.sh 并检查证书续期"
    "$ACME_BIN" --upgrade >>"$LOG_FILE" 2>&1 && log_ok "acme.sh 已升级到最新版本。" || log_warn "acme.sh 升级遇到问题，请看日志。"
    if [[ -n "$DOMAIN" ]]; then
        local rc=0
        "$ACME_BIN" --cron --home "$ACME_HOME" >>"$LOG_FILE" 2>&1 || rc=$?
        if [[ "$rc" -eq 0 ]]; then
            log_ok "证书续期检查完成（未到期自动跳过，临期已自动续签）。"
        else
            log_warn "续期检查返回码 ${rc}，请查看日志: ${LOG_FILE}"
        fi
    fi
}

update_docker_module() {
    if ! docker_is_installed; then
        log_warn "Docker 未安装，跳过更新。"
        return 0
    fi
    log_step "更新 Docker Engine 与 Compose 插件"
    apt_safe_update || return 1
    apt_safe_install --only-upgrade docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin || return 1
    log_ok "Docker 当前版本: $(docker --version)"
    log_ok "Compose 当前版本: $(docker compose version 2>/dev/null || printf '未知')"
}

update_xui_module() {
    if ! xui_is_installed; then
        log_warn "3x-ui 未安装，跳过更新。"
        return 0
    fi
    log_step "更新 3x-ui 面板"
    log_info "将通过官方安装脚本执行无损升级..."
    install_xui_module
}

update_all_modules() {
    update_nginx_module
    update_cert_module
    update_docker_module
    if xui_is_installed; then
        if prompt_yes_no "是否同时运行 3x-ui 升级脚本（交互式）？" "Y"; then
            update_xui_module
        fi
    fi
    log_ok "软件更新流程结束。"
}

# ----------------------------- 完整一键卸载 -----------------------------
run_full_uninstall() {
    load_config
    printf "\n${C_RED}${C_BOLD}════════════════════ 警告：完整一键卸载 ════════════════════${C_RESET}\n"
    printf "此操作将依次卸载并清理以下已安装组件：\n"
    printf "  1) 3x-ui 面板及服务\n"
    printf "  2) Docker Engine、Compose 插件及官方源\n"
    printf "  3) acme.sh、定时续期任务、续期钩子脚本及证书目录\n"
    printf "  4) Nginx 软件包与站点配置\n"
    printf "  5) vps / vps-deploy 全局命令与配置 (%s, %s, %s)\n\n" "$SHORT_BIN" "$INSTALL_BIN" "$CONFIG_DIR"

    local confirm=""
    prompt_input confirm "如确认完整卸载，请输入大写 UNINSTALL（其他任意输入取消）" "" || return 0
    if [[ "$confirm" != "UNINSTALL" ]]; then
        log_info "已取消完整卸载。"
        return 0
    fi

    local backup_xui_db="no"
    if [[ -f /etc/x-ui/x-ui.db ]]; then
        if prompt_yes_no "卸载前是否备份 3x-ui 数据库 (/etc/x-ui/x-ui.db -> /root/)？" "Y"; then
            backup_xui_db="yes"
        fi
    fi

    local keep_web="yes"
    if [[ -n "$DOMAIN" && -d "${WEB_BASE_DIR}/${DOMAIN}" ]]; then
        if ! prompt_yes_no "是否保留网站目录 ${WEB_BASE_DIR}/${DOMAIN}（避免误删个人网页）？" "Y"; then
            keep_web="no"
        fi
    fi

    local backup_cert="yes"
    if [[ -n "$DOMAIN" && -d "${CERT_BASE_DIR}/${DOMAIN}" ]]; then
        if ! prompt_yes_no "卸载前是否备份证书到 /root/ ？" "Y"; then
            backup_cert="no"
        fi
    fi

    local purge_docker_data="no"
    if docker_is_installed; then
        if prompt_yes_no "是否同时清空 Docker 镜像与容器数据 (/var/lib/docker)？" "N"; then
            purge_docker_data="yes"
        fi
    fi

    local remove_log="no"
    if prompt_yes_no "是否同时删除日志文件 ${LOG_FILE}？" "N"; then
        remove_log="yes"
    fi

    # 按依赖逆序清理
    xui_is_installed && uninstall_xui_module "$backup_xui_db"
    docker_is_installed && uninstall_docker_module "$purge_docker_data"
    if [[ -x "$ACME_BIN" || -d "$ACME_HOME" || -f "$CERT_RELOAD_HOOK" || ( -n "$DOMAIN" && -d "${CERT_BASE_DIR}/${DOMAIN}" ) ]]; then
        uninstall_cert_module "$backup_cert" "full"
    fi
    nginx_is_installed && uninstall_nginx_module "$keep_web"

    # 若曾切换过域名，提醒用户 /root/cert 下是否还有历史归档域名证书
    if [[ -d "$CERT_BASE_DIR" ]] && [[ -n "$(ls -A "$CERT_BASE_DIR" 2>/dev/null || true)" ]]; then
        log_info "提示：${CERT_BASE_DIR} 中还保留有历史归档域名证书，已保留未误删，可按需手动清理。"
    fi

    rm -rf "$CONFIG_DIR"
    # 仅在 /usr/local/bin/vps 是指向本脚本的软链时才删除，绝不误删外部同名程序
    if [[ -L "$SHORT_BIN" && "$(readlink -f "$SHORT_BIN" 2>/dev/null || true)" == "$INSTALL_BIN" ]]; then
        rm -f "$SHORT_BIN"
    fi
    rm -f "$INSTALL_BIN"
    [[ "$remove_log" == "yes" ]] && rm -f "$LOG_FILE"

    printf "\n${C_GREEN}${C_BOLD}[完成] 所有选定组件已按逆序清理并验证完毕。${C_RESET}\n"
    exit 0
}

# ----------------------------- 子菜单 -----------------------------
menu_module_nginx() {
    while true; do
        printf "\n${C_BOLD}--- 模块管理：Nginx 与伪装站点 ---${C_RESET}\n"
        printf "  1) 安装 / 修复 Nginx 与基础工具\n"
        printf "  2) 重新生成完整 Nginx 配置 (80 + 127.0.0.1:%s)\n" "$FALLBACK_PORT"
        printf "  3) 修改本地回落端口 (当前: %s)\n" "$FALLBACK_PORT"
        printf "  4) 重置默认示例首页（自动备份现有 index.html）\n"
        printf "  5) 启动 / 重启 / 重载 Nginx\n"
        printf "  6) 单独卸载 Nginx\n"
        printf "  0) 返回上级菜单\n"
        local ch=""
        prompt_input ch "请选择" "0" || return 0
        case "$ch" in
            1) install_base_tools; pause_enter ;;
            2)
                if ! nginx_is_installed; then
                    log_err "Nginx 尚未安装，请先执行选项 1。"
                elif [[ -z "$DOMAIN" ]]; then
                    log_err "尚未配置域名，请先执行「一键部署」。"
                elif [[ -s "${CERT_BASE_DIR}/${DOMAIN}/fullchain.pem" ]]; then
                    write_nginx_full_config "$DOMAIN" "$FALLBACK_PORT"
                else
                    log_warn "尚未签发证书，先生成 80 端口 HTTP 配置。"
                    write_nginx_http_config "$DOMAIN"
                fi
                pause_enter
                ;;
            3)
                change_fallback_port_flow ""
                pause_enter
                ;;
            4)
                if [[ -z "$DOMAIN" ]]; then
                    log_err "尚未配置域名。"
                else
                    setup_site_files "$DOMAIN" "true"
                fi
                pause_enter
                ;;
            5)
                if ! nginx_is_installed; then
                    log_err "Nginx 尚未安装。"
                elif nginx -t; then
                    systemctl restart nginx && log_ok "Nginx 已重启。" || log_err "Nginx 重启失败。"
                else
                    log_err "Nginx 配置有误，已阻止重启。"
                fi
                pause_enter
                ;;
            6)
                prompt_yes_no "确认单独卸载 Nginx？" "N" && uninstall_nginx_module "ask"
                pause_enter
                ;;
            0|q|Q) return ;;
            *) log_warn "无效选项。" ;;
        esac
    done
}

menu_module_cert() {
    while true; do
        printf "\n${C_BOLD}--- 模块管理：SSL 证书与自动续期 ---${C_RESET}\n"
        printf "  1) 查看证书详情与续期任务\n"
        printf "  2) 申请 / 补装当前域名证书（优先复用缓存，防重复申请）\n"
        printf "  3) Let's Encrypt Staging 预演测试（不消耗正式限频）\n"
        printf "  4) 强制重新签发证书 (--force，慎用)\n"
        printf "  5) 修复 cron 自动续期与联动重载钩子\n"
        printf "  6) 单独卸载 acme.sh 与证书\n"
        printf "  0) 返回上级菜单\n"
        local ch=""
        prompt_input ch "请选择" "0" || return 0
        case "$ch" in
            1)
                [[ -n "$DOMAIN" ]] && show_cert_details "$DOMAIN" || log_warn "尚未配置域名。"
                pause_enter
                ;;
            2)
                if [[ -z "$DOMAIN" ]]; then
                    prompt_and_validate_domain "" && save_config || { pause_enter; continue; }
                fi
                issue_and_install_cert "$DOMAIN" "false" && write_nginx_full_config "$DOMAIN" "$FALLBACK_PORT"
                pause_enter
                ;;
            3)
                if [[ -z "$DOMAIN" ]]; then
                    log_err "尚未配置域名。"
                else
                    test_cert_staging "$DOMAIN"
                fi
                pause_enter
                ;;
            4)
                if [[ -z "$DOMAIN" ]]; then
                    log_err "尚未配置域名。"
                elif prompt_yes_no "强制重签会消耗 Let's Encrypt 频次配额（每7天限5次），确认继续？" "N"; then
                    issue_and_install_cert "$DOMAIN" "true" && write_nginx_full_config "$DOMAIN" "$FALLBACK_PORT"
                fi
                pause_enter
                ;;
            5)
                create_cert_reload_hook
                install_acme_sh "$EMAIL"
                if [[ -n "$DOMAIN" && -x "$ACME_BIN" ]]; then
                    mkdir -p "${CERT_BASE_DIR}/${DOMAIN}"
                    "$ACME_BIN" --install-cert -d "$DOMAIN" \
                        --key-file "${CERT_BASE_DIR}/${DOMAIN}/privkey.pem" \
                        --fullchain-file "${CERT_BASE_DIR}/${DOMAIN}/fullchain.pem" \
                        --reloadcmd "${CERT_RELOAD_HOOK}" >>"$LOG_FILE" 2>&1 && log_ok "已重新绑定续期重载钩子。"
                fi
                pause_enter
                ;;
            6)
                prompt_yes_no "确认单独卸载 acme.sh 与证书？" "N" && uninstall_cert_module "ask"
                pause_enter
                ;;
            0|q|Q) return ;;
            *) log_warn "无效选项。" ;;
        esac
    done
}

menu_module_docker() {
    while true; do
        printf "\n${C_BOLD}--- 模块管理：Docker 与 Compose ---${C_RESET}\n"
        printf "  1) 安装 / 重装 Docker 与 Compose 插件\n"
        printf "  2) 启动 / 重启 Docker 服务\n"
        printf "  3) 停止 Docker 服务\n"
        printf "  4) 查看运行中的容器与版本\n"
        printf "  5) 单独卸载 Docker\n"
        printf "  0) 返回上级菜单\n"
        local ch=""
        prompt_input ch "请选择" "0" || return 0
        case "$ch" in
            1) install_docker_module; pause_enter ;;
            2) systemctl enable --now docker && systemctl restart docker && log_ok "Docker 已运行。" || log_err "Docker 启动失败。"; pause_enter ;;
            3) systemctl stop docker docker.socket 2>/dev/null && log_ok "Docker 已停止。"; pause_enter ;;
            4)
                if docker_is_installed; then
                    docker --version
                    docker compose version 2>/dev/null || true
                    printf "\n"
                    docker ps -a 2>/dev/null || true
                else
                    log_warn "Docker 未安装。"
                fi
                pause_enter
                ;;
            5)
                prompt_yes_no "确认单独卸载 Docker？" "N" && uninstall_docker_module "ask"
                pause_enter
                ;;
            0|q|Q) return ;;
            *) log_warn "无效选项。" ;;
        esac
    done
}

menu_module_xui() {
    while true; do
        printf "\n${C_BOLD}--- 模块管理：3x-ui 面板 ---${C_RESET}\n"
        printf "  1) 安装 / 重装 3x-ui 面板\n"
        printf "  2) 启动 / 重启 3x-ui 服务\n"
        printf "  3) 停止 3x-ui 服务\n"
        printf "  4) 进入原生 x-ui 交互菜单\n"
        printf "  5) 查看 3x-ui 对接参数（证书路径 + 回落地址）\n"
        printf "  6) 单独卸载 3x-ui\n"
        printf "  0) 返回上级菜单\n"
        local ch=""
        prompt_input ch "请选择" "0" || return 0
        case "$ch" in
            1) install_xui_module; pause_enter ;;
            2) systemctl restart x-ui && log_ok "3x-ui 已重启。" || log_err "3x-ui 重启失败。"; pause_enter ;;
            3) systemctl stop x-ui && log_ok "3x-ui 已停止。" || log_err "3x-ui 停止失败。"; pause_enter ;;
            4)
                if command -v x-ui >/dev/null 2>&1; then
                    x-ui </dev/tty || true
                else
                    log_warn "未检测到 x-ui 命令，请先安装。"
                fi
                ;;
            5) print_xui_integration_info; pause_enter ;;
            6)
                prompt_yes_no "确认单独卸载 3x-ui？" "N" && uninstall_xui_module "ask"
                pause_enter
                ;;
            0|q|Q) return ;;
            *) log_warn "无效选项。" ;;
        esac
    done
}

menu_domain_and_ports() {
    while true; do
        show_ports_overview
        printf "\n${C_BOLD}================ 域名与端口管理 ================${C_RESET}\n"
        printf "  1) 修改站点域名（事务化切换 + 防重签证书 + 旧域名3模式处理）\n"
        printf "  2) 修改 Nginx 本地回落端口（当前: %s，零证书消耗）\n" "$FALLBACK_PORT"
        printf "  3) 修改 3x-ui 面板登录端口（含冲突检测与 UFW 联动）\n"
        printf "  4) 同步当前域名证书到 3x-ui 面板\n"
        printf "  5) Let's Encrypt Staging 预演测试（不消耗正式限频）\n"
        printf "  0) 返回主菜单\n"
        local ch=""
        prompt_input ch "请选择" "0" || return 0
        case "$ch" in
            1) change_domain_flow ""; pause_enter ;;
            2) change_fallback_port_flow ""; pause_enter ;;
            3) change_xui_panel_port_flow ""; pause_enter ;;
            4)
                if [[ -z "$DOMAIN" ]]; then
                    log_err "尚未配置域名。"
                else
                    sync_xui_panel_cert_to_domain "$DOMAIN"
                fi
                pause_enter
                ;;
            5)
                if [[ -z "$DOMAIN" ]]; then
                    log_err "尚未配置域名。"
                else
                    test_cert_staging "$DOMAIN"
                fi
                pause_enter
                ;;
            0|q|Q) return ;;
            *) log_warn "无效选项。" ;;
        esac
    done
}

menu_modules() {
    while true; do
        printf "\n${C_BOLD}================ 模块独立管理 ================${C_RESET}\n"
        printf "  1) Nginx 与伪装站点（安装 / 重配 / 改端口 / 重置首页 / 卸载）\n"
        printf "  2) SSL 证书与自动续期（查看 / 重签 / 修 cron / 卸载）\n"
        printf "  3) Docker 与 Compose（安装 / 启停 / 看容器 / 卸载）\n"
        printf "  4) 3x-ui 面板（安装 / 启停 / 原生菜单 / 对接参数 / 卸载）\n"
        printf "  0) 返回主菜单\n"
        local ch=""
        prompt_input ch "请选择模块" "0" || return 0
        case "$ch" in
            1) menu_module_nginx ;;
            2) menu_module_cert ;;
            3) menu_module_docker ;;
            4) menu_module_xui ;;
            0|q|Q) return ;;
            *) log_warn "无效选项。" ;;
        esac
    done
}

menu_updates() {
    while true; do
        printf "\n${C_BOLD}================ 软件更新中心 ================${C_RESET}\n"
        printf "  1) 一键更新全部已安装模块\n"
        printf "  2) 仅更新 Nginx 与基础工具\n"
        printf "  3) 仅升级 acme.sh 并检查证书续期\n"
        printf "  4) 仅更新 Docker 与 Compose 插件\n"
        printf "  5) 仅更新 3x-ui 面板\n"
        printf "  0) 返回主菜单\n"
        local ch=""
        prompt_input ch "请选择" "0" || return 0
        case "$ch" in
            1) update_all_modules; pause_enter ;;
            2) update_nginx_module; pause_enter ;;
            3) update_cert_module; pause_enter ;;
            4) update_docker_module; pause_enter ;;
            5) update_xui_module; pause_enter ;;
            0|q|Q) return ;;
            *) log_warn "无效选项。" ;;
        esac
    done
}

menu_tools() {
    while true; do
        printf "\n${C_BOLD}================ 证书与运维工具 ================${C_RESET}\n"
        printf "  1) 查看 3x-ui 常用对接参数（证书路径 + 回落地址）\n"
        printf "  2) 测试证书续期与联动重载钩子\n"
        printf "  3) 更换域名并重新配置站点与证书\n"
        printf "  4) 防火墙 (UFW) 快速检查与放行 80/443\n"
        printf "  5) 备份当前网站目录与证书到 /root/\n"
        printf "  6) 查看脚本运行日志（最近 50 行）\n"
        printf "  0) 返回主菜单\n"
        local ch=""
        prompt_input ch "请选择" "0" || return 0
        case "$ch" in
            1) print_xui_integration_info; pause_enter ;;
            2)
                if [[ -x "$ACME_BIN" ]]; then
                    "$ACME_BIN" --cron --home "$ACME_HOME"
                else
                    log_warn "acme.sh 未安装。"
                fi
                if [[ -x "$CERT_RELOAD_HOOK" ]]; then
                    log_info "测试执行联动重载钩子..."
                    "$CERT_RELOAD_HOOK" && log_ok "联动重载钩子执行成功。"
                fi
                pause_enter
                ;;
            3)
                change_domain_flow ""
                pause_enter
                ;;
            4) check_ufw_firewall; pause_enter ;;
            5)
                if [[ -z "$DOMAIN" ]]; then
                    log_warn "尚未配置域名，无可备份内容。"
                else
                    local bak="/root/vps-deploy-backup-${DOMAIN}-$(date '+%Y%m%d%H%M%S').tar.gz"
                    local items=()
                    [[ -d "${WEB_BASE_DIR}/${DOMAIN}" ]] && items+=("${WEB_BASE_DIR}/${DOMAIN}")
                    [[ -d "${CERT_BASE_DIR}/${DOMAIN}" ]] && items+=("${CERT_BASE_DIR}/${DOMAIN}")
                    [[ -f "/etc/nginx/sites-available/${DOMAIN}" ]] && items+=("/etc/nginx/sites-available/${DOMAIN}")
                    [[ -f "/etc/nginx/conf.d/${DOMAIN}.conf" ]] && items+=("/etc/nginx/conf.d/${DOMAIN}.conf")
                    [[ -f "$CONFIG_FILE" ]] && items+=("$CONFIG_FILE")
                    if [[ "${#items[@]}" -gt 0 ]]; then
                        tar -czf "$bak" "${items[@]}" 2>/dev/null && log_ok "备份成功: ${bak}" || log_err "备份失败。"
                    else
                        log_warn "未找到可备份的站点或证书文件。"
                    fi
                fi
                pause_enter
                ;;
            6)
                printf "\n${C_BOLD}最近 50 行日志 (${LOG_FILE}):${C_RESET}\n"
                hr_line
                tail -n 50 "$LOG_FILE" 2>/dev/null || printf "(暂无日志)\n"
                hr_line
                pause_enter
                ;;
            0|q|Q) return ;;
            *) log_warn "无效选项。" ;;
        esac
    done
}

# ----------------------------- 主菜单与 CLI 入口 -----------------------------
main_menu() {
    # 首次运行未配置时友好提示
    if [[ ! -f "$CONFIG_FILE" ]]; then
        print_status_dashboard
        printf "\n${C_CYAN}检测到这是首次运行（尚未保存站点配置）。${C_RESET}\n"
        printf "${C_DIM}提示：若本机之前装过 Nginx/Docker/3x-ui 等软件，可先选 n 进入菜单执行第 3 项「已有软件与版本差异体检」。${C_RESET}\n"
        if prompt_yes_no "是否立即开始「一键检查与完整部署」？" "Y"; then
            run_full_deploy ""
            pause_enter
        fi
    fi

    while true; do
        print_status_dashboard
        printf "  ${C_GREEN}1.${C_RESET} 一键检查与完整部署（支持新装 / 断点续装）\n"
        printf "  ${C_GREEN}2.${C_RESET} 深度健康检查（DNS、端口占用、证书、续期、连通性）\n"
        printf "  ${C_GREEN}3.${C_RESET} 已有软件与版本差异体检（来源/版本/重复冲突检测，按需可选）\n"
        printf "  ${C_GREEN}4.${C_RESET} 域名与端口管理（修改域名 / 改回落端口 / 改 3x-ui 端口）\n"
        printf "  ${C_GREEN}5.${C_RESET} 模块独立管理（单装 / 重装 / 启停 / 卸载）\n"
        printf "  ${C_GREEN}6.${C_RESET} 软件更新中心（全量更新 / 分模块更新）\n"
        printf "  ${C_GREEN}7.${C_RESET} 证书与运维工具（3x-ui 对接参数 / 测试续期 / 备份 / 日志）\n"
        printf "  ${C_RED}8.${C_RESET} 完整一键卸载（安全分级清理，可选保留数据）\n"
        printf "  0. 退出\n"
        hr_line
        local choice=""
        prompt_input choice "请输入功能编号" "0" || choice="0"
        case "$choice" in
            1) run_full_deploy ""; pause_enter ;;
            2) run_deep_health_check; pause_enter ;;
            3) run_software_audit "true"; pause_enter ;;
            4) menu_domain_and_ports ;;
            5) menu_modules ;;
            6) menu_updates ;;
            7) menu_tools ;;
            8) run_full_uninstall ;;
            0|q|Q)
                if [[ "$SHORT_CMD_READY" == "true" ]]; then
                    printf "再见！随时输入 ${C_CYAN}vps${C_RESET} 或 ${C_CYAN}vps-deploy${C_RESET} 可重新进入本管理面板。\n"
                else
                    printf "再见！随时输入 ${C_CYAN}vps-deploy${C_RESET} 可重新进入本管理面板。\n"
                fi
                if xui_is_installed; then
                    printf "提示：输入 ${C_CYAN}x-ui${C_RESET} 可直接进入 3x-ui 原生管理菜单。\n"
                else
                    printf "${C_DIM}提示：安装 3x-ui 后，随时输入 x-ui 即可进入 3x-ui 原生管理菜单。${C_RESET}\n"
                fi
                exit 0
                ;;
            *) log_warn "无效选项，请输入 0-8。" ;;
        esac
    done
}

show_help() {
    cat <<EOF
vps-deploy.sh v${SCRIPT_VERSION} - VPS 伪装站 + SSL 自动续期 + Docker + 3x-ui 部署与管理工具

用法（首次运行后支持短命令 'vps' 与完整命令 'vps-deploy'）:
  vps                                打开交互式状态看板与管理菜单
  vps install [域名]                 一键检查并完整部署（支持断点续装）
  vps domain [新域名]                事务化修改站点域名（防重签 + 旧域名3模式处理）
  vps port [新回落端口]              修改 Nginx 本地回落端口（不消耗证书配额）
  vps xui-port [新面板端口]          修改 3x-ui 面板登录端口（含冲突检测与 UFW 联动）
  vps ports                          查看 SSH / 80 / 443 / 回落 / 3x-ui 端口全景
  vps status                         查看各模块运行状态总览
  vps check                          执行深度健康检查（DNS/端口/证书/防火墙）
  vps audit [--report-only]          执行已有软件与版本差异体检（来源/冲突/重复检测）
  vps info                           查看 3x-ui 对接参数（证书路径与回落地址）
  vps test-cert [域名]               Let's Encrypt Staging 预演签发（零配额消耗）
  vps renew [--force]                手动触发证书续期检查（可选 --force 强刷）
  vps update [--all]                 更新已安装模块（不加 --all 打开更新菜单）
  vps uninstall                      执行安全分级一键卸载
  vps help                           显示本帮助信息

关键路径:
  快捷命令: ${SHORT_BIN} -> ${INSTALL_BIN}
  配置文件: ${CONFIG_FILE}
  签发记录: ${CERT_HISTORY_FILE}
  日志文件: ${LOG_FILE}
  重载钩子: ${CERT_RELOAD_HOOK}
EOF
}

main() {
    require_root
    ensure_log_file
    detect_os
    detect_ipv6
    load_config
    self_install_command

    local subcmd="${1:-}"
    shift 2>/dev/null || true

    case "$subcmd" in
        ""|menu)
            main_menu
            ;;
        install|deploy)
            run_full_deploy "${1:-}"
            ;;
        domain|change-domain)
            change_domain_flow "${1:-}"
            ;;
        port|fallback-port)
            change_fallback_port_flow "${1:-}"
            ;;
        xui-port|panel-port)
            change_xui_panel_port_flow "${1:-}"
            ;;
        ports)
            show_ports_overview
            ;;
        test-cert|staging)
            local td="${1:-$DOMAIN}"
            if [[ -z "$td" ]]; then
                log_err "请指定域名或先配置主域名: vps-deploy test-cert <域名>"
                exit 1
            fi
            test_cert_staging "$(sanitize_domain "$td")"
            ;;
        status)
            print_status_dashboard
            ;;
        check|doctor)
            run_deep_health_check
            ;;
        audit)
            if [[ "${1:-}" == "--report-only" ]]; then
                run_software_audit "false"
            else
                run_software_audit "true"
            fi
            ;;
        info)
            print_xui_integration_info
            ;;
        renew)
            if [[ -z "$DOMAIN" ]]; then
                log_err "尚未配置域名，请先运行: vps-deploy install <域名>"
                exit 1
            fi
            if [[ "${1:-}" == "--force" ]]; then
                issue_and_install_cert "$DOMAIN" "true"
            else
                update_cert_module
            fi
            ;;
        update)
            if [[ "${1:-}" == "--all" ]]; then
                update_all_modules
            else
                menu_updates
            fi
            ;;
        uninstall)
            run_full_uninstall
            ;;
        -h|--help|help)
            show_help
            ;;
        *)
            log_err "未知子命令: ${subcmd}"
            show_help
            exit 1
            ;;
    esac
}

main "$@"
