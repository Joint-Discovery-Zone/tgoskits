#!/usr/bin/env bash
# =============================================================================
# tgdev.sh - TGOSKits 一键开发环境（任意普通 Linux 机器，脚本放在仓库根目录）
#
# 用法（把本脚本放到 tgoskits/ 目录后执行）:
#   ./tgdev.sh                 # = up && shell
#   ./tgdev.sh doctor          # 环境体检
#   ./tgdev.sh up              # 确保 Docker/仓库/镜像/容器就绪（幂等）
#   ./tgdev.sh shell           # 进入容器（默认 /workspace）
#   ./tgdev.sh build [args]    # 容器内 cargo xtask 构建（默认 arceos build）
#   ./tgdev.sh run [args]      # 容器内 cargo xtask 运行（默认 arceos qemu hello）
#   ./tgdev.sh xtask <args>    # 原样透传 cargo xtask
#   ./tgdev.sh logs [-f]       # 查看容器与 dockerd 日志
#   ./tgdev.sh down [--keep-daemon]  # 删除容器；只停本脚本启动的 dockerd
#
# 仓库路径默认 = 脚本所在目录；也可用 TGDEV_REPO 覆盖。
# 外置配置优先级: $TGDEV_ENV_FILE > 仓库/.tgdev.env（若已存在）> ~/.tgdev.env。
# 脚本不写死任何代理/IP；优先继承 HTTPS_PROXY/HTTP_PROXY/ALL_PROXY 环境变量。
# 从 Windows 复制/编辑过的话，先执行: sed -i 's/\r$//' tgdev.sh
# =============================================================================
set -euo pipefail
IFS=$' \t\n'

# ---------------------------------------------------------------------------
# 常量与路径
# ---------------------------------------------------------------------------
SCRIPT_NAME="$(basename "$0")"
SCRIPT_DIR="$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
HOME_DIR="${HOME:-/root}"


# 配置优先级：显式指定 > 仓库内已有 > 用户家目录
if [ -n "${TGDEV_ENV_FILE:-}" ]; then
    ENV_FILE="$TGDEV_ENV_FILE"
elif [ -f "$SCRIPT_DIR/.tgdev.env" ]; then
    ENV_FILE="$SCRIPT_DIR/.tgdev.env"
else
    ENV_FILE="$HOME_DIR/.tgdev.env"
fi

TGDEV_DIR="${TGDEV_DIR:-$HOME_DIR/.tgdev}"
LOG_DIR="$TGDEV_DIR/logs"
LOG_FILE="$LOG_DIR/tgdev.log"
DOCKERD_PID_FILE="$TGDEV_DIR/dockerd.pid"
PULL_STAMP="$TGDEV_DIR/last-pull-attempt"
TGDEV_READY=0
DAEMON_LAUNCH=""
mkdir -p "$LOG_DIR"

# 日志过大时轮转（保留一份）
if [ -f "$LOG_FILE" ] && [ "$(stat -c %s "$LOG_FILE" 2>/dev/null || echo 0)" -gt 10485760 ]; then
    mv -f "$LOG_FILE" "$LOG_FILE.1" 2>/dev/null || true
fi

# ---------------------------------------------------------------------------
# 颜色 / 输出
# ---------------------------------------------------------------------------
if [ -t 1 ] && [ "${NO_COLOR:-}" = "" ]; then
    C_RESET=$'\033[0m'; C_RED=$'\033[1;31m'; C_GREEN=$'\033[1;32m'
    C_YELLOW=$'\033[1;33m'; C_BLUE=$'\033[1;34m'; C_CYAN=$'\033[1;36m'; C_DIM=$'\033[2m'
else
    C_RESET=''; C_RED=''; C_GREEN=''; C_YELLOW=''; C_BLUE=''; C_CYAN=''; C_DIM=''
fi

_log_raw() { printf '%s\n' "$*" >>"$LOG_FILE"; }
info() { printf '%s[INFO]%s %s\n' "$C_BLUE" "$C_RESET" "$*"; _log_raw "[INFO] $*"; }
ok()   { printf '%s[ OK ]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; _log_raw "[ OK ] $*"; }
warn() { printf '%s[WARN]%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; _log_raw "[WARN] $*"; }
err()  { printf '%s[FAIL]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; _log_raw "[FAIL] $*"; }

die() {
    local msg="$1" fix="${2:-}"
    err "$msg"
    if [ -n "$fix" ]; then
        printf '%s      修复建议:%s %s\n' "$C_CYAN" "$C_RESET" "$fix" >&2
        _log_raw "[FIX ] $fix"
    fi
    printf '%s      日志:%s %s\n' "$C_DIM" "$C_RESET" "$LOG_FILE" >&2
    exit 1
}

cleanup() {
    local rc=$?
    trap - EXIT INT TERM
    if [ "$rc" -ne 0 ]; then
        printf '%s      详细日志: %s%s\n' "$C_DIM" "$LOG_FILE" "$C_RESET" >&2
    fi
    exit "$rc"
}
trap cleanup EXIT INT TERM

# ---------------------------------------------------------------------------
# 外置配置（不存在则生成默认文件到家目录，避免污染仓库）
# ---------------------------------------------------------------------------
if [ ! -f "$ENV_FILE" ]; then
    mkdir -p "$(dirname "$ENV_FILE")"
    cat >"$ENV_FILE" <<'EOF'
# TGOSKits 开发环境配置（由 tgdev.sh 自动 source）
# 修改后无需重装，下次执行脚本即生效。
# 每行用 ${VAR:-默认值} 形式，保证命令行环境变量优先级高于本文件。

# ---- 仓库 ---------------------------------------------------------------
# 留空 = 使用脚本所在目录（把 tgdev.sh 放进 tgoskits 根目录即可）
TGDEV_REPO="${TGDEV_REPO:-}"
TGDEV_UPSTREAM="${TGDEV_UPSTREAM:-https://github.com/rcore-os/tgoskits.git}"
# GitHub 加速前缀，空格分隔；留空则只直连
TGDEV_GIT_MIRRORS="${TGDEV_GIT_MIRRORS:-https://ghfast.top/ https://gh-proxy.com/}"

# ---- 容器镜像 -----------------------------------------------------------
TGDEV_IMAGE="${TGDEV_IMAGE:-ghcr.io/rcore-os/tgoskits-container:latest}"
TGDEV_IMAGE_MIRRORS="${TGDEV_IMAGE_MIRRORS:-ghcr.nju.edu.cn ghcr.m.daocloud.io}"
TGDEV_CONTAINER="${TGDEV_CONTAINER:-tgoskits-dev}"
TGDEV_CARGO_VOLUME="${TGDEV_CARGO_VOLUME:-tgoskits-cargo-cache}"
TGDEV_CARGO_GIT_VOLUME="${TGDEV_CARGO_GIT_VOLUME:-tgoskits-cargo-git-cache}"

# ---- 执行模式 -----------------------------------------------------------
# auto   = 能连上 Docker 就用容器；在无权限的容器内自动改为 host（直接当前环境执行）
# docker = 强制用容器（默认行为）
# host   = 不用 Docker，直接在当前机器/容器里跑 cargo xtask（适合 Dev Container）
TGDEV_ENGINE="${TGDEV_ENGINE:-auto}"

# ---- Docker 守护进程 ----------------------------------------------------
# auto   = 已运行则直接用；否则优先 systemctl，其次手动后台启动 dockerd
# none   = 不管守护进程，只要求 docker info 可用
# systemd= 只用 systemctl start docker
# manual = 手动后台启动 dockerd（WSL2 / 无 systemd 的环境）
TGDEV_DAEMON_MODE="${TGDEV_DAEMON_MODE:-auto}"
# manual 模式下启动的 dockerd 可执行文件（普通机器上通常是 /usr/sbin/dockerd）
TGDEV_DOCKERD_BIN="${TGDEV_DOCKERD_BIN:-dockerd}"
# manual 模式附加参数，例如 "--iptables=false"（WSL2 常见 iptables 兼容问题）
TGDEV_DOCKERD_ARGS="${TGDEV_DOCKERD_ARGS:-}"
# 等待 dockerd 就绪的秒数
TGDEV_DAEMON_WAIT="${TGDEV_DAEMON_WAIT:-60}"

# ---- 代理 ---------------------------------------------------------------
# 留空 = 继承环境的 HTTPS_PROXY/HTTP_PROXY/ALL_PROXY；
# 否则用 TGDEV_PROXY_HOST:TGDEV_PROXY_PORT 组装。
# TGDEV_PROXY_AUTODETECT=auto：WSL2 下自动取网关 IP，普通 Linux 不猜代理；
# 也可显式设置 1（总是尝试网关）或 0（从不）。
TGDEV_PROXY_HOST="${TGDEV_PROXY_HOST:-}"
TGDEV_PROXY_PORT="${TGDEV_PROXY_PORT:-7890}"
TGDEV_PROXY_SCHEME="${TGDEV_PROXY_SCHEME:-http}"
TGDEV_PROXY_AUTODETECT="${TGDEV_PROXY_AUTODETECT:-auto}"
TGDEV_NO_PROXY="${TGDEV_NO_PROXY:-127.0.0.1,localhost,::1,.local}"

# ---- 日志 / 容器运行参数 ------------------------------------------------
TGDEV_DOCKER_LOG="${TGDEV_DOCKER_LOG:-}"
TGDEV_PORTS="${TGDEV_PORTS:-}"
# 容器网络模式：留空 = 默认 bridge；设成 host 时容器直接用宿主网络
# （当 dockerd 无法建 iptables NAT 规则时，配合 TGDEV_DOCKERD_ARGS="--iptables=false" 使用）
TGDEV_CONTAINER_NETWORK="${TGDEV_CONTAINER_NETWORK:-}"
TGDEV_CONTAINER_USER="${TGDEV_CONTAINER_USER:-}"
# down 时是否停止 dockerd（默认 0：不碰系统 Docker；仅停止本脚本启动的）
TGDEV_DOWN_STOP_DOCKERD="${TGDEV_DOWN_STOP_DOCKERD:-0}"

# ---- 行为开关 -----------------------------------------------------------
TGDEV_PULL_ALWAYS="${TGDEV_PULL_ALWAYS:-0}"
TGDEV_PULL_OPTIONAL="${TGDEV_PULL_OPTIONAL:-1}"
TGDEV_PULL_INTERVAL="${TGDEV_PULL_INTERVAL:-300}"
EOF
fi
# shellcheck disable=SC1090
source "$ENV_FILE"

# 安全默认值（兼容旧版配置缺字段）
: "${TGDEV_REPO:=}"
: "${TGDEV_UPSTREAM:=https://github.com/rcore-os/tgoskits.git}"
: "${TGDEV_GIT_MIRRORS:=https://ghfast.top/ https://gh-proxy.com/}"
: "${TGDEV_IMAGE:=ghcr.io/rcore-os/tgoskits-container:latest}"
: "${TGDEV_IMAGE_MIRRORS:=ghcr.nju.edu.cn ghcr.m.daocloud.io}"
: "${TGDEV_CONTAINER:=tgoskits-dev}"
: "${TGDEV_CARGO_VOLUME:=tgoskits-cargo-cache}"
: "${TGDEV_CARGO_GIT_VOLUME:=tgoskits-cargo-git-cache}"
: "${TGDEV_ENGINE:=auto}"
: "${TGDEV_DAEMON_MODE:=auto}"
: "${TGDEV_DOCKERD_BIN:=dockerd}"
: "${TGDEV_DOCKERD_ARGS:=}"
: "${TGDEV_DAEMON_WAIT:=60}"
: "${TGDEV_PROXY_HOST:=}"
: "${TGDEV_PROXY_PORT:=7890}"
: "${TGDEV_PROXY_SCHEME:=http}"
: "${TGDEV_PROXY_AUTODETECT:=auto}"
: "${TGDEV_NO_PROXY:=127.0.0.1,localhost,::1,.local}"
: "${TGDEV_DOCKER_LOG:=$LOG_DIR/dockerd.log}"
: "${TGDEV_PORTS:=}"
: "${TGDEV_CONTAINER_NETWORK:=}"
: "${TGDEV_CONTAINER_USER:=}"
: "${TGDEV_DOWN_STOP_DOCKERD:=0}"
: "${TGDEV_PULL_ALWAYS:=0}"
: "${TGDEV_PULL_OPTIONAL:=1}"
: "${TGDEV_PULL_INTERVAL:=300}"

# 仓库默认 = 脚本所在目录；旧配置里若写了 $HOME/tgoskits 仍然兼容
if [ -z "$TGDEV_REPO" ]; then
    TGDEV_REPO="$SCRIPT_DIR"
fi

# ---------------------------------------------------------------------------
# 代理探测（优先继承环境变量，不假设 Windows/WSL 网关）
# ---------------------------------------------------------------------------
detect_gateway_ip() {
    ip route show default 2>/dev/null | awk 'NR==1 {print $3; exit}'
}

is_wsl() { grep -qiE 'microsoft|wsl' /proc/version 2>/dev/null; }
in_container() { [ -f /.dockerenv ] || grep -qaE 'docker|containerd|kubepods' /proc/1/cgroup 2>/dev/null; }
# CapEff 全 0 = 容器被 --cap-drop=ALL，无法运行 dockerd
caps_zero() { grep -qE '^CapEff:[[:space:]]*0+[[:space:]]*$' /proc/self/status 2>/dev/null; }

resolve_engine() {
    case "${TGDEV_ENGINE:-auto}" in
        host|docker) return 0 ;;
        auto)
            if docker info >/dev/null 2>&1; then
                TGDEV_ENGINE=docker
            elif in_container; then
                TGDEV_ENGINE=host
                warn "当前容器无法访问 Docker，且 CapEff=$(awk '/^CapEff:/{print $2}' /proc/self/status 2>/dev/null)；改为 TGDEV_ENGINE=host（直接在本容器执行）"
            else
                TGDEV_ENGINE=docker
            fi
            ;;
        *) TGDEV_ENGINE=auto ;;
    esac
}

# auto：WSL2 下自动探测 Windows 宿主代理，普通 Linux 不凭空造代理
_AUTODETECT="$TGDEV_PROXY_AUTODETECT"
case "$_AUTODETECT" in
    auto|"") if is_wsl; then _AUTODETECT=1; else _AUTODETECT=0; fi ;;
    1|0) ;;
    *) _AUTODETECT=0 ;;
esac

INHERITED_PROXY="${HTTPS_PROXY:-${https_proxy:-${ALL_PROXY:-${all_proxy:-}}}}"
if [ -n "$INHERITED_PROXY" ]; then
    TGDEV_PROXY="$INHERITED_PROXY"
elif [ -n "$TGDEV_PROXY_HOST" ]; then
    TGDEV_PROXY="${TGDEV_PROXY_SCHEME}://${TGDEV_PROXY_HOST}:${TGDEV_PROXY_PORT}"
elif [ "$_AUTODETECT" = "1" ]; then
    _gw="$(detect_gateway_ip)"
    if [ -n "$_gw" ]; then
        TGDEV_PROXY="${TGDEV_PROXY_SCHEME}://${_gw}:${TGDEV_PROXY_PORT}"
    else
        TGDEV_PROXY=""
    fi
else
    TGDEV_PROXY=""
fi

probe_url() {
    local proxy="$1" url="$2" tmo="${3:-6}" code=""
    if [ -n "$proxy" ]; then
        code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time "$tmo" -x "$proxy" "$url" 2>/dev/null || true)
    else
        code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time "$tmo" "$url" 2>/dev/null || true)
    fi
    if [ -n "$code" ] && [ "$code" != "000" ]; then
        return 0
    fi
    return 1
}

_PROXY_OK=""; _DIRECT_OK=""; _MIRROR_OK=""
proxy_ok() {
    if [ -z "$_PROXY_OK" ]; then
        if [ -n "$TGDEV_PROXY" ] && probe_url "$TGDEV_PROXY" "https://ghcr.io/v2/" 5; then
            _PROXY_OK=1
        else
            _PROXY_OK=0
        fi
    fi
    [ "$_PROXY_OK" = "1" ]
}

direct_ok() {
    if [ -z "$_DIRECT_OK" ]; then
        if probe_url "" "https://ghcr.io/v2/" 8; then _DIRECT_OK=1; else _DIRECT_OK=0; fi
    fi
    [ "$_DIRECT_OK" = "1" ]
}

mirror_ok() {
    if [ -z "$_MIRROR_OK" ]; then
        local m
        _MIRROR_OK=0
        for m in $TGDEV_IMAGE_MIRRORS; do
            if probe_url "" "https://$m/v2/" 5; then _MIRROR_OK=1; break; fi
        done
    fi
    [ "$_MIRROR_OK" = "1" ]
}

# ---------------------------------------------------------------------------
# Docker 守护进程（普通 Linux 上通常是 systemd 管理的系统服务）
# ---------------------------------------------------------------------------
docker_running() { docker info >/dev/null 2>&1; }

run_root() {
    if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo -n "$@"; fi
}

systemd_usable() {
    command -v systemctl >/dev/null 2>&1 || return 1
    systemctl list-units --type=service >/dev/null 2>&1
}

start_daemon_systemd() {
    info "通过 systemd 启动 docker.service ..."
    if ! run_root systemctl start docker; then
        return 1
    fi
    DAEMON_LAUNCH="systemd"
}

start_daemon_manual() {
    # 非 root 时必须能免密 sudo，否则后台进程会立刻退出，极难排查
    if [ "$(id -u)" -ne 0 ] && ! sudo -n true 2>/dev/null; then
        die "手动启动 dockerd 需要 root 或免密 sudo" \
            "用 root 执行 ./$SCRIPT_NAME up，或配置 sudo 免密；普通 Linux 机器建议直接用默认 TGDEV_DAEMON_MODE=auto（systemd）"
    fi
    if ! command -v "$TGDEV_DOCKERD_BIN" >/dev/null 2>&1; then
        # 非 root 用户的 PATH 常缺 /usr/sbin
        local cand
        for cand in /usr/sbin/dockerd /usr/bin/dockerd /usr/local/bin/dockerd; do
            if [ -x "$cand" ]; then TGDEV_DOCKERD_BIN="$cand"; break; fi
        done
    fi
    if ! command -v setsid >/dev/null 2>&1; then
        die "缺少 setsid 命令（后台脱离终端需要）" "安装 util-linux：apt-get install util-linux"
    fi
    if ! command -v "$TGDEV_DOCKERD_BIN" >/dev/null 2>&1; then
        die "找不到 dockerd 可执行文件: $TGDEV_DOCKERD_BIN" \
            "安装 Docker Engine，或在 $ENV_FILE 里把 TGDEV_DOCKERD_BIN 设为实际路径（如 /usr/sbin/dockerd）"
    fi

    mkdir -p "$LOG_DIR" "$(dirname "$TGDEV_DOCKER_LOG")"
    local -a envs=()
    if proxy_ok; then
        info "手动 dockerd 将使用代理: $TGDEV_PROXY"
        envs=(env "HTTP_PROXY=$TGDEV_PROXY" "HTTPS_PROXY=$TGDEV_PROXY" \
                   "ALL_PROXY=$TGDEV_PROXY" "NO_PROXY=$TGDEV_NO_PROXY")
    elif direct_ok; then
        warn "代理不可用（${TGDEV_PROXY:-未设置}），ghcr.io 直连可达，继续。"
    else
        warn "代理与直连均不可达，稍后尝试镜像加速站。"
    fi

    # 附加参数（可选）
    local -a dargs=()
    if [ -n "${TGDEV_DOCKERD_ARGS:-}" ]; then
        # read -a 不会做路径通配展开，比 dargs=($VAR) 安全
        read -r -a dargs <<<"$TGDEV_DOCKERD_ARGS"
    fi

    info "生效参数: mode=$TGDEV_DAEMON_MODE bin=$TGDEV_DOCKERD_BIN args=${TGDEV_DOCKERD_ARGS:-<none>} container_net=${TGDEV_CONTAINER_NETWORK:-bridge}"
    case " $TGDEV_DOCKERD_ARGS " in
        *" --iptables=false "*)
            if [ "${TGDEV_CONTAINER_NETWORK:-}" != "host" ]; then
                warn "已关闭 Docker iptables，但 TGDEV_CONTAINER_NETWORK 不是 host：容器将没有出网 NAT，建议设为 host"
            fi
            ;;
    esac
    info "后台启动 dockerd（setsid + nohup，不依赖 systemctl）..."
    # 用显式的 if 分支拼接，避免老版本 bash 在 set -u 下对空数组展开报 unbound
    if [ "$(id -u)" -eq 0 ]; then
        if [ "${#envs[@]}" -gt 0 ] && [ "${#dargs[@]}" -gt 0 ]; then
            setsid "${envs[@]}" "$TGDEV_DOCKERD_BIN" "${dargs[@]}" </dev/null >>"$TGDEV_DOCKER_LOG" 2>&1 &
        elif [ "${#envs[@]}" -gt 0 ]; then
            setsid "${envs[@]}" "$TGDEV_DOCKERD_BIN" </dev/null >>"$TGDEV_DOCKER_LOG" 2>&1 &
        elif [ "${#dargs[@]}" -gt 0 ]; then
            setsid "$TGDEV_DOCKERD_BIN" "${dargs[@]}" </dev/null >>"$TGDEV_DOCKER_LOG" 2>&1 &
        else
            setsid "$TGDEV_DOCKERD_BIN" </dev/null >>"$TGDEV_DOCKER_LOG" 2>&1 &
        fi
    else
        if [ "${#envs[@]}" -gt 0 ] && [ "${#dargs[@]}" -gt 0 ]; then
            setsid sudo -n "${envs[@]}" "$TGDEV_DOCKERD_BIN" "${dargs[@]}" </dev/null >>"$TGDEV_DOCKER_LOG" 2>&1 &
        elif [ "${#envs[@]}" -gt 0 ]; then
            setsid sudo -n "${envs[@]}" "$TGDEV_DOCKERD_BIN" </dev/null >>"$TGDEV_DOCKER_LOG" 2>&1 &
        elif [ "${#dargs[@]}" -gt 0 ]; then
            setsid sudo -n "$TGDEV_DOCKERD_BIN" "${dargs[@]}" </dev/null >>"$TGDEV_DOCKER_LOG" 2>&1 &
        else
            setsid sudo -n "$TGDEV_DOCKERD_BIN" </dev/null >>"$TGDEV_DOCKER_LOG" 2>&1 &
        fi
    fi
    local pid=$!
    printf '%s' "$pid" >"$DOCKERD_PID_FILE"
    DAEMON_LAUNCH="manual"
    # disown 只接受 jobspec；用 %% 表示最近一个后台作业，避免 bash 报
    # "wait_for: No record of process N"（传 PID 会被当作作业号）。
    disown %% 2>/dev/null || true
}

# 根据 dockerd 日志给出针对性建议（iptables/nft 权限是最常见的 WSL2/受限环境故障）
daemon_failure_hint() {
    local log="${1:-$TGDEV_DOCKER_LOG}"
    if grep -qiE 'iptables|nftables|nf_tables|Permission denied|Operation not permitted' "$log" 2>/dev/null; then
        printf '%s\n' "${C_YELLOW}诊断: dockerd 无法初始化 bridge 网络（iptables/nftables 权限不足）。${C_RESET}" >&2
        printf '%s\n' "  原因通常是进程缺少 CAP_NET_ADMIN，或 WSL2 内核的 nf_tables 受限。" >&2
        if in_container && caps_zero; then
            printf '%s\n' "  ${C_RED}当前容器 CapEff=0（无任何 capabilities），dockerd 无法在此启动。${C_RESET}" >&2
            printf '%s\n' "  推荐: 在宿主机运行本脚本；或挂载宿主 /var/run/docker.sock 并安装 docker CLI。" >&2
        elif in_container; then
            printf '%s\n' "  ${C_RED}检测到当前就在一个容器里${C_RESET}：容器内跑 dockerd 需要宿主给 --privileged 或 --cap-add=NET_ADMIN；" >&2
            printf '%s\n' "  最稳妥的做法是退出这个容器，在宿主机上运行 tgdev.sh。" >&2
        fi
        printf '%s\n' "  处理方式（按环境选一个）:" >&2
        printf '%s\n' "   1) 若在容器/受限环境: 需要 --privileged 或 --cap-add=NET_ADMIN；否则改到宿主机跑 Docker" >&2
        printf '%s\n' "   2) WSL2/普通机: 切到 legacy iptables" >&2
        printf '%s\n' "        sudo update-alternatives --set iptables  /usr/sbin/iptables-legacy" >&2
        printf '%s\n' "        sudo update-alternatives --set ip6tables /usr/sbin/ip6tables-legacy" >&2
        printf '%s\n' "   3) 关闭 Docker 的 iptables 并让容器用宿主网络（写入 $ENV_FILE）:" >&2
        printf '%s\n' '        TGDEV_DAEMON_MODE="manual"' >&2
        printf '%s\n' '        TGDEV_DOCKERD_ARGS="--iptables=false --ip6tables=false"' >&2
        printf '%s\n' '        TGDEV_CONTAINER_NETWORK="host"' >&2
        printf '%s\n' "      然后 ./$SCRIPT_NAME down && ./$SCRIPT_NAME up" >&2
        printf '%s\n' "  注意: 若已设置 --iptables=false 仍出现本错误，说明参数没生效——" >&2
        printf '%s\n' "        检查 TGDEV_DAEMON_MODE 是否为 manual（systemd 路径会忽略 TGDEV_DOCKERD_ARGS），" >&2
        printf '%s\n' "        并用 ps -o args= -C dockerd 确认 dockerd 命令行里带上了该参数。" >&2
    fi
}

start_dockerd() {
    command -v docker >/dev/null 2>&1 || die "找不到 docker CLI" \
        "安装 Docker Engine（docker-ce / docker.io），或检查 PATH"
    if docker_running; then
        ok "Docker 守护进程已在运行（Server $(docker info --format '{{.ServerVersion}}' 2>/dev/null)）"
        return 0
    fi

    # 容器内无 capability 时，启动 dockerd 必然失败，直接给出可执行方案
    if in_container && caps_zero; then
        die "当前容器 CapEff=0（没有任何 capabilities），无法运行 dockerd" \
            "二选一：1) 退出容器，在宿主机运行 ./$SCRIPT_NAME；2) 把宿主 /var/run/docker.sock 挂进容器并安装 docker CLI，之后本脚本会直接使用宿主 Docker"
    fi

    case "$TGDEV_DAEMON_MODE" in
        none)
            die "Docker 守护进程未运行，且 TGDEV_DAEMON_MODE=none" \
                "先启动系统 Docker（例如 sudo systemctl start docker），或设置 TGDEV_DAEMON_MODE=auto/systemd/manual" ;;
        systemd)
            start_daemon_systemd || die "systemctl 启动 docker 失败" \
                "执行 systemctl status docker 查看原因；普通用户需 sudo 权限" ;;
        manual)
            start_daemon_manual ;;
        auto)
            if systemd_usable; then
                if start_daemon_systemd; then :; else warn "systemd 启动失败，回退到手动 dockerd"; start_daemon_manual; fi
            elif [ "$(id -u)" -eq 0 ] || sudo -n true 2>/dev/null; then
                start_daemon_manual
            else
                die "Docker 未运行且无权限启动" \
                    "用 root 执行，或把当前用户加入 docker 组，或配置 sudo 免密"
            fi
            ;;
        *)
            die "未知的 TGDEV_DAEMON_MODE: $TGDEV_DAEMON_MODE" \
                "可选值: auto | none | systemd | manual" ;;
    esac

    local i
    for i in $(seq 1 "$TGDEV_DAEMON_WAIT"); do
        if docker_running; then
            # 手动启动时 $! 在 root 下就是 dockerd（setsid 直接 exec）；
            # 非 root 的 sudo 包装场景则取该子进程，避免误把系统已有 dockerd 记进来。
            if [ "$DAEMON_LAUNCH" = "manual" ]; then
                local wrapper real
                wrapper=$(cat "$DOCKERD_PID_FILE" 2>/dev/null || true)
                real=$(pgrep -P "$wrapper" -x dockerd 2>/dev/null | head -n1 || true)
                if [ -n "$real" ]; then
                    printf '%s' "$real" >"$DOCKERD_PID_FILE"
                elif [ -n "$wrapper" ]; then
                    printf '%s' "$wrapper" >"$DOCKERD_PID_FILE"
                fi
            fi
            ok "Docker 守护进程已就绪（Server $(docker info --format '{{.ServerVersion}}' 2>/dev/null)）"
            return 0
        fi
        sleep 1
    done

    err "Docker 守护进程在 60 秒内未就绪。最近日志："
    tail -n 20 "$TGDEV_DOCKER_LOG" 2>/dev/null | sed 's/^/    /' >&2 || true
    daemon_failure_hint "$TGDEV_DOCKER_LOG"
    die "Docker 启动失败" \
        "查看 $TGDEV_DOCKER_LOG；确认无旧进程、磁盘充足；然后重跑 ./$SCRIPT_NAME up" 
}

# ---------------------------------------------------------------------------
# 仓库
# ---------------------------------------------------------------------------
repo_ready() { [ -f "$TGDEV_REPO/Cargo.toml" ] && [ -d "$TGDEV_REPO/xtask" ]; }

clone_repo() {
    local parent; parent=$(dirname "$TGDEV_REPO")
    local tmp="${TGDEV_REPO}.clone.$$"
    local -a urls=()
    local m
    for m in $TGDEV_GIT_MIRRORS; do urls+=("${m}${TGDEV_UPSTREAM}"); done
    urls+=("$TGDEV_UPSTREAM")

    mkdir -p "$parent"
    local u tmo
    for u in "${urls[@]}"; do
        tmo=600
        if [ "$u" = "$TGDEV_UPSTREAM" ]; then
            tmo=900
        elif ! probe_url "" "${u}/info/refs?service=git-upload-pack" 10; then
            warn "加速前缀不可达，跳过: $u"
            continue
        fi
        info "尝试克隆: $u"
        rm -rf "$tmp"
        if GIT_TERMINAL_PROMPT=0 timeout -k 10 "$tmo" git clone "$u" "$tmp" >>"$LOG_FILE" 2>&1; then
            mv "$tmp" "$TGDEV_REPO"
            ok "仓库已克隆到 $TGDEV_REPO"
            return 0
        fi
        warn "克隆失败: $u（详见 $LOG_FILE）"
    done
    rm -rf "$tmp"
    die "无法克隆 TGOSKits 仓库" \
        "检查网络，或手动执行 git clone $TGDEV_UPSTREAM $TGDEV_REPO"
}

ensure_repo() {
    if is_wsl; then
        case "$TGDEV_REPO" in
            /mnt/*) warn "仓库位于 Windows 盘（$TGDEV_REPO），WSL2 下编译会非常慢；建议移到 ~/tgoskits" ;;
        esac
    fi
    if [ -d "$TGDEV_REPO/.git" ]; then
        if repo_ready; then
            ok "仓库已存在: $TGDEV_REPO"
        else
            die "目录存在但不是完整仓库: $TGDEV_REPO" \
                "确认 TGDEV_REPO 指向 tgoskits 根目录，或删除该目录后重跑 ./$SCRIPT_NAME up"
        fi
        local now last age=999999
        now=$(date +%s)
        if [ -f "$PULL_STAMP" ]; then
            last=$(cat "$PULL_STAMP" 2>/dev/null || echo 0)
            case "$last" in ''|*[!0-9]*) last=0 ;; esac
            age=$((now - last))
        fi
        if [ "${TGDEV_PULL_INTERVAL:-0}" -gt 0 ] && [ "$age" -lt "$TGDEV_PULL_INTERVAL" ]; then
            ok "仓库已存在（${age}s 前检查过更新，跳过本次 git pull）"
        else
            info "尝试 git pull 更新（失败不阻塞，可离线开发）..."
            printf '%s' "$now" >"$PULL_STAMP" 2>/dev/null || true
            local remote
            remote=$(git -C "$TGDEV_REPO" remote get-url origin 2>/dev/null || true)
            if [ -n "$remote" ] && ! probe_url "" "${remote%.git}/info/refs?service=git-upload-pack" 5; then
                warn "远程仓库不可达，跳过 git pull（继续使用本地代码）"
            elif GIT_TERMINAL_PROMPT=0 timeout -k 5 60 git -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=10 -C "$TGDEV_REPO" pull --ff-only >>"$LOG_FILE" 2>&1; then
                ok "仓库已更新到最新"
            elif [ "$TGDEV_PULL_OPTIONAL" = "1" ]; then
                warn "git pull 失败（网络/本地改动），继续使用当前代码。"
                warn "如需立即重试：TGDEV_PULL_INTERVAL=0 ./$SCRIPT_NAME up"
            else
                die "git pull 失败" "检查网络或先处理本地改动；也可设置 TGDEV_PULL_OPTIONAL=1"
            fi
        fi
    elif [ -e "$TGDEV_REPO" ]; then
        die "路径已存在但不是 git 仓库: $TGDEV_REPO" \
            "把本脚本放到真正的 tgoskits 目录，或设置 TGDEV_REPO 指向正确路径"
    else
        clone_repo
    fi
    repo_ready || die "仓库缺少 Cargo.toml 或 xtask 目录: $TGDEV_REPO" \
                       "确认脚本位于 tgoskits 根目录；否则删除后重新克隆"
}

# ---------------------------------------------------------------------------
# 镜像
# ---------------------------------------------------------------------------
image_exists() { docker image inspect "$TGDEV_IMAGE" >/dev/null 2>&1; }
image_path() { printf '%s' "${TGDEV_IMAGE#ghcr.io/}"; }

pull_canonical() {
    local tmo="${1:-300}"
    info "拉取 $TGDEV_IMAGE（最多等待 ${tmo}s）..."
    if timeout -k 10 "$tmo" docker pull "$TGDEV_IMAGE" >>"$LOG_FILE" 2>&1; then
        return 0
    fi
    return 1
}

pull_mirror() {
    local m ref
    case "$TGDEV_IMAGE" in
        ghcr.io/*) ;;
        *) warn "自定义镜像不在 ghcr.io，跳过镜像加速站"; return 1 ;;
    esac
    for m in $TGDEV_IMAGE_MIRRORS; do
        ref="$m/$(image_path)"
        info "尝试镜像加速站: $ref"
        if timeout -k 10 900 docker pull "$ref" >>"$LOG_FILE" 2>&1; then
            docker tag "$ref" "$TGDEV_IMAGE"
            ok "已从 $m 拉取并标记为 $TGDEV_IMAGE"
            return 0
        fi
        warn "镜像加速站失败: $m"
    done
    return 1
}

ensure_image() {
    if image_exists; then
        if [ "$TGDEV_PULL_ALWAYS" = "1" ]; then
            info "TGDEV_PULL_ALWAYS=1，检查镜像更新..."
            if pull_canonical 300; then ok "镜像已是最新"; else warn "镜像更新失败，继续使用本地镜像"; fi
        else
            ok "镜像已存在: $TGDEV_IMAGE"
        fi
        return 0
    fi

    if proxy_ok; then
        info "代理可用，直接拉取官方镜像。"
        if pull_canonical 1800; then ok "镜像拉取完成"; return 0; fi
        warn "官方源拉取失败，尝试加速站..."
    elif direct_ok; then
        if pull_canonical 300; then ok "镜像拉取完成（直连）"; return 0; fi
        warn "直连拉取超时/失败，切换到镜像加速站..."
    fi

    if pull_mirror; then return 0; fi

    die "无法获取容器镜像 $TGDEV_IMAGE" \
        "检查网络/代理，或在 $ENV_FILE 的 TGDEV_IMAGE_MIRRORS 中配置可用加速站；然后重跑 ./$SCRIPT_NAME up"
}

# ---------------------------------------------------------------------------
# 容器
# ---------------------------------------------------------------------------
container_exists() { docker inspect "$TGDEV_CONTAINER" >/dev/null 2>&1; }
container_running() {
    [ "$(docker inspect -f '{{.State.Running}}' "$TGDEV_CONTAINER" 2>/dev/null || echo false)" = "true" ]
}

container_mount_ok() {
    local src dst
    src=$(realpath "$TGDEV_REPO" 2>/dev/null || printf '%s' "$TGDEV_REPO")
    dst=$(docker inspect -f '{{range .Mounts}}{{if eq .Destination "/workspace"}}{{.Source}}{{end}}{{end}}' "$TGDEV_CONTAINER" 2>/dev/null || true)
    if [ -z "$dst" ]; then
        return 1
    fi
    [ "$(realpath "$dst" 2>/dev/null || printf '%s' "$dst")" = "$src" ]
}

image_cargo_home() {
    local ch
    ch=$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$TGDEV_IMAGE" 2>/dev/null \
         | sed -n 's/^CARGO_HOME=//p' | head -n1)
    printf '%s' "${ch:-/opt/cargo}"
}

create_container() {
    docker volume create "$TGDEV_CARGO_VOLUME" >/dev/null
    docker volume create "$TGDEV_CARGO_GIT_VOLUME" >/dev/null

    local cargo_home; cargo_home=$(image_cargo_home)
    local -a args=(
        --name "$TGDEV_CONTAINER"
        --hostname tgoskits-dev
        -v "$TGDEV_REPO:/workspace"
        -v "$TGDEV_CARGO_VOLUME:$cargo_home/registry"
        -v "$TGDEV_CARGO_GIT_VOLUME:$cargo_home/git"
        -w /workspace
    )
    if [ -n "$TGDEV_CONTAINER_NETWORK" ]; then
        args+=(--network "$TGDEV_CONTAINER_NETWORK")
    fi
    if [ -n "$TGDEV_CONTAINER_USER" ]; then
        args+=(--user "$TGDEV_CONTAINER_USER")
    fi
    local p
    for p in $TGDEV_PORTS; do
        args+=(-p "$p")
    done

    info "创建开发容器 $TGDEV_CONTAINER ..."
    # 安全：不使用 --privileged，不挂载 docker.sock，不默认映射端口。
    docker run -d "${args[@]}" "$TGDEV_IMAGE" sleep infinity >>"$LOG_FILE" 2>&1 \
        || die "容器创建失败" "查看 $LOG_FILE；确认镜像可用且端口 $TGDEV_PORTS 未被占用"

    local i
    for i in $(seq 1 20); do
        container_running && break
        sleep 0.5
    done
    container_running || die "容器创建后未运行" "执行 docker logs $TGDEV_CONTAINER 查看原因"
    ok "容器已创建并运行"
}

ensure_container() {
    if container_exists; then
        if ! container_mount_ok; then
            warn "容器 /workspace 挂载与当前仓库路径不一致，重建容器（cargo 缓存卷保留）。"
            docker rm -f "$TGDEV_CONTAINER" >/dev/null 2>&1 || true
            create_container
            return 0
        fi
        local cimg iimg
        cimg=$(docker inspect -f '{{.Image}}' "$TGDEV_CONTAINER" 2>/dev/null || true)
        iimg=$(docker image inspect -f '{{.Id}}' "$TGDEV_IMAGE" 2>/dev/null || true)
        if [ -n "$cimg" ] && [ -n "$iimg" ] && [ "$cimg" != "$iimg" ]; then
            warn "检测到容器镜像已更新，重建容器以应用新环境（仓库与 cargo 缓存卷保留）。"
            docker rm -f "$TGDEV_CONTAINER" >/dev/null 2>&1 || true
            create_container
            return 0
        fi
        if ! container_running; then
            info "启动已存在的容器 $TGDEV_CONTAINER ..."
            docker start "$TGDEV_CONTAINER" >/dev/null || die "无法启动容器" "执行 docker logs $TGDEV_CONTAINER 查看原因"
        fi
        ok "容器运行中: $TGDEV_CONTAINER"
    else
        create_container
    fi
}

welcome_banner() {
    cat <<'EOF'
────────────────────────────────────────────────────────────
 TGOSKits 开发容器  |  workdir: /workspace  |  QEMU: TCG（脚本不传 -enable-kvm）
 常用命令:
   cargo xtask arceos qemu  --package arceos-helloworld --arch aarch64
   cargo xtask arceos build --package arceos-helloworld --arch aarch64
   cargo xtask starry rootfs --arch aarch64
   cargo xtask starry qemu   --arch aarch64
   cargo xtask axvisor qemu  --arch aarch64
   cargo xtask --help
 宿主机快捷方式:
   ./tgdev.sh build ...   ./tgdev.sh run ...   ./tgdev.sh logs
 退出容器: exit
────────────────────────────────────────────────────────────
EOF
}

# ---------------------------------------------------------------------------
# 子命令
# ---------------------------------------------------------------------------
ensure_ready() {
    if [ "$TGDEV_READY" = "1" ]; then return 0; fi
    resolve_engine
    if [ "$TGDEV_ENGINE" = "host" ]; then
        ensure_repo
        command -v cargo >/dev/null 2>&1 || die "当前环境没有 cargo，无法以 host 模式运行" \
            "安装 Rust 工具链，或在宿主机用 Docker 模式运行本脚本"
        TGDEV_READY=1
        return 0
    fi
    start_dockerd
    ensure_repo
    ensure_image
    ensure_container
    TGDEV_READY=1
}

cmd_up() {
    info "TGOSKits 环境启动中（仓库: $TGDEV_REPO）"
    ensure_ready
    printf '\n'
    if [ "$TGDEV_ENGINE" = "host" ]; then
        ok "环境就绪（host 模式：直接在当前环境执行 cargo xtask）。"
    else
        ok "环境就绪。运行 ./$SCRIPT_NAME shell 进入容器。"
        printf '     或直接 ./%s（等价于 up && shell）\n' "$SCRIPT_NAME"
    fi
}

cmd_shell() {
    ensure_ready
    if [ "$TGDEV_ENGINE" = "host" ]; then
        cd "$TGDEV_REPO"
        exec "${SHELL:-bash}"
    fi
    local -a tty=(-i)
    [ -t 0 ] && tty=(-it)
    local banner; banner=$(welcome_banner)
    docker exec "${tty[@]}" -w /workspace \
        -e TERM="${TERM:-xterm-256color}" \
        -e TGDEV_BANNER="$banner" \
        "$TGDEV_CONTAINER" bash -c 'printf "%b\n" "$TGDEV_BANNER"; exec bash'
}

run_in_container() {
    ensure_ready
    if [ "$TGDEV_ENGINE" = "host" ]; then
        info "直接执行: $*"
        _log_raw "[EXEC-host] $*"
        ( cd "$TGDEV_REPO" && "$@" )
        return $?
    fi
    local -a tty=(-i)
    [ -t 0 ] && [ -t 1 ] && tty=(-it)
    local rc=0
    info "容器内执行: $*"
    _log_raw "[EXEC] $*"
    docker exec "${tty[@]}" -w /workspace "$TGDEV_CONTAINER" "$@" 2>&1 | tee -a "$LOG_FILE"
    rc=${PIPESTATUS[0]}
    if [ "$rc" -ne 0 ]; then
        die "命令执行失败（退出码 $rc）: $*" \
            "日志见 $LOG_FILE；可运行 ./$SCRIPT_NAME shell 进入容器手动排查"
    fi
    return 0
}

cmd_build() {
    local -a args=("$@")
    if [ "${#args[@]}" -eq 0 ] || [[ "${args[0]}" == -* ]]; then
        args=(arceos build "${args[@]}")
    fi
    run_in_container cargo xtask "${args[@]}"
}

cmd_run() {
    local -a args=("$@")
    if [ "${#args[@]}" -eq 0 ]; then
        args=(arceos qemu --package arceos-helloworld --arch aarch64)
    elif [[ "${args[0]}" == -* ]]; then
        args=(arceos qemu "${args[@]}")
    fi
    run_in_container cargo xtask "${args[@]}"
}

cmd_logs() {
    if [ "${TGDEV_ENGINE:-auto}" = "host" ]; then
        info "host 模式没有容器日志；日志: $LOG_FILE"
        return 0
    fi
    local follow=0
    [ "${1:-}" = "-f" ] && follow=1
    if container_exists; then
        info "容器日志: $TGDEV_CONTAINER"
        if [ "$follow" = "1" ]; then docker logs -f --tail 100 "$TGDEV_CONTAINER"; else docker logs --tail 100 "$TGDEV_CONTAINER"; fi 2>&1 || true
    else
        warn "容器 $TGDEV_CONTAINER 不存在"
    fi
    if [ -f "$TGDEV_DOCKER_LOG" ]; then
        printf '\n'
        info "dockerd 日志（末尾 60 行）: $TGDEV_DOCKER_LOG"
        tail -n 60 "$TGDEV_DOCKER_LOG" || true
    fi
}

cmd_down() {
    if [ "${TGDEV_ENGINE:-auto}" = "host" ]; then
        info "host 模式没有容器需要清理"
        return 0
    fi
    local keep=0
    [ "${1:-}" = "--keep-daemon" ] && keep=1

    if container_exists; then
        info "停止并删除容器 $TGDEV_CONTAINER（cargo 缓存卷保留）..."
        docker rm -f "$TGDEV_CONTAINER" >/dev/null 2>&1 || true
        ok "容器已删除"
    else
        ok "容器不存在，无需清理"
    fi

    if [ "$keep" = "1" ]; then
        info "保留 Docker 守护进程（--keep-daemon）"
        return 0
    fi

    # 只依据本脚本写的 PID 文件停止 dockerd，绝不误杀系统 Docker。
    local pid=""
    if [ -f "$DOCKERD_PID_FILE" ]; then
        pid=$(cat "$DOCKERD_PID_FILE" 2>/dev/null || true)
    fi
    if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then
        if [ "$TGDEV_DOWN_STOP_DOCKERD" = "1" ]; then
            warn "PID 文件不存在或进程已退出；为避免影响系统 Docker，跳过停止"
        else
            info "Docker 守护进程不是本脚本启动的，保持不变"
        fi
        rm -f "$DOCKERD_PID_FILE" 2>/dev/null || true
        return 0
    fi

    # PID 文件存在且进程存活 = 本脚本启动的，默认停止（WSL2 一键退出的预期行为）
    info "停止本脚本启动的 dockerd（PID $pid）..."
    kill -TERM "$pid" 2>/dev/null || true
    local i
    for i in $(seq 1 30); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 1
    done
    if kill -0 "$pid" 2>/dev/null; then
        warn "dockerd 未在 30 秒内退出，强制结束"
        kill -KILL "$pid" 2>/dev/null || true
    fi
    rm -f "$DOCKERD_PID_FILE"
    ok "dockerd 已停止"
}

# doctor 输出
PASS_COUNT=0; WARN_COUNT=0; FAIL_COUNT=0
d_pass() { printf '%s[PASS]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; _log_raw "[PASS] $*"; PASS_COUNT=$((PASS_COUNT+1)); }
d_warn() { printf '%s[WARN]%s %s\n' "$C_YELLOW" "$C_RESET" "$*"; _log_raw "[WARN] $*"; WARN_COUNT=$((WARN_COUNT+1)); }
d_fail() { printf '%s[FAIL]%s %s\n' "$C_RED" "$C_RESET" "$*"; _log_raw "[FAIL] $*"; FAIL_COUNT=$((FAIL_COUNT+1)); }
d_info() { printf '%s[INFO]%s %s\n' "$C_BLUE" "$C_RESET" "$*"; _log_raw "[INFO] $*"; }

cmd_doctor() {
    printf '%s\n' "${C_CYAN}TGOSKits 环境体检${C_RESET}"
    printf '%s\n' "配置: $ENV_FILE"
    printf '%s\n' "执行模式: $TGDEV_ENGINE"
    printf '%s\n\n' "日志: $LOG_FILE"

    if [ "$TGDEV_ENGINE" = "host" ]; then
        d_pass "host 模式：直接在当前环境执行，不使用 Docker"
        if command -v cargo >/dev/null 2>&1; then
            d_pass "cargo: $(cargo --version 2>/dev/null)"
        else
            d_fail "未找到 cargo" "安装 Rust 工具链，或在宿主机使用 Docker 模式"
        fi
        if repo_ready; then
            d_pass "仓库完整: $TGDEV_REPO"
        else
            d_fail "仓库不完整（缺 Cargo.toml/xtask）: $TGDEV_REPO" "确认脚本放在 tgoskits 根目录"
        fi
        local host_avail
        host_avail=$(df -Pk "$TGDEV_REPO" 2>/dev/null | awk 'NR==2 {printf "%d", $4/1048576}')
        if [ "${host_avail:-0}" -ge 20 ]; then
            d_pass "磁盘可用: ${host_avail} GB"
        else
            d_fail "磁盘可用不足: ${host_avail:-0} GB（建议 ≥ 20 GB）" "清理磁盘"
        fi
        printf '\n'
        if [ "$FAIL_COUNT" -gt 0 ]; then
            printf '%s体检结果: %d 项通过, %d 项警告, %d 项失败%s\n' "$C_RED" "$PASS_COUNT" "$WARN_COUNT" "$FAIL_COUNT" "$C_RESET"
            exit 1
        fi
        printf '%s体检结果: %d 项通过, %d 项警告, 0 项失败%s\n' "$C_GREEN" "$PASS_COUNT" "$WARN_COUNT" "$C_RESET"
        return 0
    fi

    # 1. 系统（信息项，不再假设 WSL2/Ubuntu）
    local pretty uname_s
    pretty=$(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-unknown}" || echo unknown)
    uname_s=$(uname -sr 2>/dev/null || echo unknown)
    d_info "系统: $pretty ($uname_s)"
    if grep -qiE 'microsoft|wsl' /proc/version 2>/dev/null; then
        d_info "检测到 WSL2 内核；TGDEV_DAEMON_MODE=$TGDEV_DAEMON_MODE，容器 QEMU 走 TCG"
    else
        d_info "普通 Linux 环境；Docker 由 $TGDEV_DAEMON_MODE 模式管理"
    fi

    # 1.1 是否在容器内（dockerd 需要 CAP_NET_ADMIN）
    if in_container; then
        if docker_running; then
            d_pass "容器内可直接访问 Docker（宿主 socket 已挂载）"
        elif caps_zero; then
            d_fail "容器内 CapEff=0（没有任何 capabilities），无法启动 dockerd" \
                   "在宿主机运行本脚本，或挂载宿主 /var/run/docker.sock 并安装 docker CLI"
        else
            d_warn "当前运行在容器内；容器内启动 dockerd 需要宿主授予 --privileged 或 --cap-add=NET_ADMIN"
        fi
    fi

    # 2. 用户权限
    if [ "$(id -u)" -eq 0 ]; then
        d_pass "用户: root"
    elif docker info >/dev/null 2>&1; then
        d_pass "用户: $(id -un)（可直接访问 docker）"
    elif sudo -n true 2>/dev/null; then
        d_pass "用户: $(id -un)（sudo 免密可用）"
    else
        d_warn "用户 $(id -un) 无法直接访问 docker，且无 sudo 免密（up 可能失败）"
    fi

    # 3. 仓库路径（默认就是脚本所在目录）
    if repo_ready; then
        d_pass "仓库完整: $TGDEV_REPO（脚本目录: $SCRIPT_DIR）"
    elif [ -d "$TGDEV_REPO/.git" ]; then
        d_fail "仓库不完整（缺 Cargo.toml/xtask）: $TGDEV_REPO" "确认脚本位于 tgoskits 根目录"
    else
        d_warn "仓库尚未克隆（首次 up 会克隆到 $TGDEV_REPO）"
    fi

    # 4. Docker CLI
    if command -v docker >/dev/null 2>&1; then
        d_pass "docker CLI: $(docker --version 2>/dev/null | cut -d, -f1)"
    else
        d_fail "未安装 docker CLI" "安装 Docker Engine（docker-ce / docker.io）后重试"
    fi

    # 4.1 脚本依赖的基础命令
    local missing_tools=""
    command -v curl >/dev/null 2>&1 || missing_tools="$missing_tools curl"
    command -v git  >/dev/null 2>&1 || missing_tools="$missing_tools git"
    command -v realpath >/dev/null 2>&1 || missing_tools="$missing_tools realpath"
    command -v timeout  >/dev/null 2>&1 || missing_tools="$missing_tools timeout"
    command -v setsid   >/dev/null 2>&1 || missing_tools="$missing_tools setsid"
    if [ -z "$missing_tools" ]; then
        d_pass "基础命令: curl / git / realpath / timeout / setsid 均可用"
    else
        d_fail "缺少基础命令:$missing_tools" "安装对应软件包（如 apt-get install curl git coreutils）"
    fi

    # 5. dockerd
    if docker_running; then
        d_pass "Docker 守护进程: Server $(docker info --format '{{.ServerVersion}}' 2>/dev/null)"
    elif [ "$TGDEV_DAEMON_MODE" = "none" ]; then
        d_fail "dockerd 未运行，且 TGDEV_DAEMON_MODE=none" "启动系统 Docker 或修改该配置"
    elif systemd_usable; then
        d_warn "dockerd 未运行；TGDEV_DAEMON_MODE=$TGDEV_DAEMON_MODE，up 时会通过 systemd 启动"
    else
        if command -v "$TGDEV_DOCKERD_BIN" >/dev/null 2>&1; then
            d_warn "dockerd 未运行；up 时会手动启动（$TGDEV_DOCKERD_BIN，需 root/sudo）"
        else
            d_fail "dockerd 未运行，且找不到可执行文件: $TGDEV_DOCKERD_BIN" \
                   "安装 Docker Engine，或在 $ENV_FILE 设置 TGDEV_DOCKERD_BIN=/usr/sbin/dockerd"
        fi
    fi

    # 5.1 iptables/NAT 能力（dockerd 初始化 bridge 网络依赖它）
    if docker_running; then
        d_info "iptables 检查跳过（Docker 已运行，说明网络初始化已通过）"
    elif ! command -v iptables >/dev/null 2>&1; then
        d_warn "未找到 iptables（dockerd 可能无法初始化 bridge 网络）"
    else
        local ipt_cmd=(iptables)
        [ "$(id -u)" -eq 0 ] || ipt_cmd=(sudo -n iptables)
        if "${ipt_cmd[@]}" -t nat -L -n >/dev/null 2>&1; then
            d_pass "iptables NAT 可用（dockerd 可初始化 bridge）"
        elif command -v iptables-legacy >/dev/null 2>&1 \
             && { [ "$(id -u)" -eq 0 ] && iptables-legacy -t nat -L -n >/dev/null 2>&1 \
                  || sudo -n iptables-legacy -t nat -L -n >/dev/null 2>&1; }; then
            d_warn "nf_tables 后端不可用，但 iptables-legacy 可用" \
                   "执行: sudo update-alternatives --set iptables /usr/sbin/iptables-legacy"
        else
            d_fail "iptables NAT 不可用（缺 CAP_NET_ADMIN 或 nf_tables 受限）" \
                   "容器内需 --cap-add=NET_ADMIN；或设置 TGDEV_DOCKERD_ARGS=\"--iptables=false --ip6tables=false\" 且 TGDEV_CONTAINER_NETWORK=host"
        fi
    fi

    # 6. 网络
    if is_wsl; then
        d_info "WSL2：代理自动探测=$_AUTODETECT，TGDEV_PROXY=${TGDEV_PROXY:-未设置}"
    fi
    if proxy_ok; then
        d_pass "代理可用: $TGDEV_PROXY"
    elif direct_ok; then
        d_pass "ghcr.io 直连可达（代理 ${TGDEV_PROXY:-未设置} 不可用或未设置）"
    elif mirror_ok; then
        d_pass "代理与直连不可用，但镜像加速站可达"
    else
        d_fail "代理、直连与镜像加速站均不可达" \
               "设置 HTTPS_PROXY 环境变量，或在 $ENV_FILE 配置代理/镜像站"
    fi

    # 7. 镜像
    if image_exists; then
        d_pass "镜像已存在: $TGDEV_IMAGE"
    else
        d_warn "镜像未拉取（up 时自动拉取，约 2.4 GB）"
    fi

    # 8. 容器
    if container_running; then
        d_pass "开发容器运行中: $TGDEV_CONTAINER"
    elif container_exists; then
        d_warn "开发容器已停止（up 会启动）"
    else
        d_warn "开发容器未创建（up 会创建）"
    fi

    # 9. cargo 缓存卷
    if docker volume inspect "$TGDEV_CARGO_VOLUME" >/dev/null 2>&1; then
        d_pass "cargo 缓存卷: $TGDEV_CARGO_VOLUME"
    else
        d_warn "cargo 缓存卷未创建（首次 up 自动创建）"
    fi

    # 10. 磁盘（检查仓库所在文件系统）
    local avail_gb
    avail_gb=$(df -Pk "$TGDEV_REPO" 2>/dev/null | awk 'NR==2 {printf "%d", $4/1048576}')
    if [ "${avail_gb:-0}" -ge 20 ]; then
        d_pass "磁盘可用: ${avail_gb} GB（仓库所在分区）"
    else
        d_fail "磁盘可用不足: ${avail_gb:-0} GB（建议 ≥ 20 GB）" "清理磁盘或换一个分区存放仓库"
    fi

    # 11. KVM（信息项）
    if [ -e /dev/kvm ]; then
        d_pass "KVM: 存在 /dev/kvm；脚本与容器默认不做设备映射，QEMU 走 TCG"
    else
        d_info "KVM: 未检测到 /dev/kvm；QEMU 使用 TCG"
    fi

    printf '\n'
    if [ "$FAIL_COUNT" -gt 0 ]; then
        printf '%s体检结果: %d 项通过, %d 项警告, %d 项失败%s\n' "$C_RED" "$PASS_COUNT" "$WARN_COUNT" "$FAIL_COUNT" "$C_RESET"
        exit 1
    fi
    printf '%s体检结果: %d 项通过, %d 项警告, 0 项失败%s\n' "$C_GREEN" "$PASS_COUNT" "$WARN_COUNT" "$C_RESET"
}

usage() {
    awk 'NR>1 { if ($0 ~ /^# =+$/) next; if ($0 ~ /^#/) { sub(/^# ?/, ""); print } else { exit } }' "$0"
}

# ---------------------------------------------------------------------------
# 入口
# ---------------------------------------------------------------------------
main() {
    local cmd="${1:-}"
    [ "$#" -gt 0 ] && shift || true
    if [ "$cmd" != "" ] && [ "$cmd" != "-h" ] && [ "$cmd" != "--help" ] && [ "$cmd" != "help" ]; then
        resolve_engine
    fi
    case "$cmd" in
        "")           cmd_up; cmd_shell ;;
        doctor)       cmd_doctor ;;
        up)           cmd_up ;;
        shell)        cmd_shell ;;
        build)        cmd_build "$@" ;;
        run)          cmd_run "$@" ;;
        xtask)        run_in_container cargo xtask "$@" ;;
        logs)         cmd_logs "$@" ;;
        down)         cmd_down "$@" ;;
        -h|--help|help) usage ;;
        *)            err "未知子命令: $cmd"; usage; exit 2 ;;
    esac
}

main "$@"
