#!/usr/bin/env bash
# tg-app-test.sh — 在另一台设备上验证 StarryOS apps 的 QEMU 用例
#
# 用法:
#   ./tg-app-test.sh check
#   ./tg-app-test.sh list  [--arch aarch64]
#   ./tg-app-test.sh run   [--arch all|x86_64|aarch64|riscv64|loongarch64]
#                          [--mode default|full|smoke]
#                          [--only app1,app2]
#                          [--dry-run]
#                          [--detach]
#   ./tg-app-test.sh board -t linux-perf -b OrangePi-5-Plus \
#                          --board-config apps/starry/linux-perf/board-orangepi-5-plus.toml \
#                          --server <ostool-server> --port <port>
#
# 环境变量:
#   TG_REPO       仓库根目录（默认: 当前目录，必须包含 apps/starry）
#   TG_ENGINE     docker | host（默认: docker）
#   TG_IMAGE      ghcr.io/rcore-os/tgoskits-container:latest
#   TG_CONTAINER  复用容器名（默认 tg-app-test）
#   TG_LOG_DIR    日志根目录（默认 ~/tg-app-test-logs）
#   TG_TIMEOUT    单个 app 超时秒数（默认 7200）
#
# 退出码: 失败用例数（0 = 全部通过）

set -euo pipefail

REPO="${TG_REPO:-$PWD}"
ENGINE="${TG_ENGINE:-docker}"
IMAGE="${TG_IMAGE:-ghcr.io/rcore-os/tgoskits-container:latest}"
CONTAINER="${TG_CONTAINER:-tg-app-test}"
LOG_ROOT="${TG_LOG_DIR:-$HOME/tg-app-test-logs}"
APP_TIMEOUT="${TG_TIMEOUT:-7200}"
ARCHES=(x86_64 aarch64 riscv64 loongarch64)

die() { echo "error: $*" >&2; exit 1; }
info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }

need_repo() {
    [ -d "$REPO/apps/starry" ] || die "TG_REPO=$REPO 下没有 apps/starry"
    [ -f "$REPO/Cargo.toml" ] || die "TG_REPO=$REPO 不是 TGOSKits 仓库根"
}

# ---------- 引擎 ----------
container_running() {
    docker ps --format '{{.Names}}' 2>/dev/null | grep -Fxq "$CONTAINER"
}

# docker 是否真正可用（命令存在且能连上 daemon）
docker_usable() {
    command -v docker >/dev/null 2>&1 || return 1
    docker info >/dev/null 2>&1
}

# gdb-smoke needs debugfs rdump to preserve root-owned filesystem entries.
# Docker is already privileged, while host mode is runnable only when it is root.
gdb_smoke_skipped() {
    [ "$ENGINE" = host ] && [ "${EUID:-$(id -u)}" -ne 0 ]
}

# 若请求 docker 但不可用，自动回退到 host 引擎
resolve_engine() {
    [ "$ENGINE" = docker ] || return 0
    if docker_usable; then
        return 0
    fi
    if command -v docker >/dev/null 2>&1; then
        warn "docker 不可用（daemon 未运行或无权限访问 /var/run/docker.sock），自动回退到 host 引擎"
        warn "如需使用 docker：把当前用户加入 docker 组（sudo usermod -aG docker \$USER 后重新登录）"
    else
        warn "找不到 docker，自动回退到 host 引擎"
    fi
    ENGINE=host
}

ensure_container() {
    resolve_engine
    [ "$ENGINE" = docker ] || return 0

    if [ "${TG_PULL:-0}" = 1 ]; then
        info "pull $IMAGE"
        docker pull "$IMAGE"
    fi

    if container_running; then
        return 0
    fi

    if docker ps -a --format '{{.Names}}' | grep -Fxq "$CONTAINER"; then
        info "启动已有容器 $CONTAINER"
        docker start "$CONTAINER" >/dev/null 2>&1 || true
    else
        # 复用本机已有的 cargo 缓存卷，避免新容器重新拉 crates.io 索引（会卡住）
        local vol_args=()
        if docker volume inspect tgoskits-cargo-cache >/dev/null 2>&1; then
            vol_args+=(-v tgoskits-cargo-cache:/opt/cargo/registry)
        fi
        if docker volume inspect tgoskits-cargo-git-cache >/dev/null 2>&1; then
            vol_args+=(-v tgoskits-cargo-git-cache:/opt/cargo/git)
        fi

        info "创建容器 $CONTAINER（挂载 $REPO -> /workspace）"
        local run_err
        if ! run_err=$(docker run -d --name "$CONTAINER" \
                -v "$REPO":/workspace -w /workspace "${vol_args[@]}" \
                "$IMAGE" sleep infinity 2>&1); then
            # 并发启动时的竞争：别人已经建好了，直接启动
            if ! docker start "$CONTAINER" >/dev/null 2>&1; then
                die "创建容器失败: $run_err"
            fi
        fi
    fi

    # 容器刚启动时稍等 init 完成
    for _ in $(seq 1 30); do
        if docker exec "$CONTAINER" true >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    die "容器 $CONTAINER 启动失败"
}

# 在仓库内执行命令（自动选择 docker / host）
if [ "${TG_CARGO_OFFLINE:-0}" = 1 ]; then
    DOCKER_ENV=(-e CARGO_NET_OFFLINE=true)
    HOST_ENV_PREFIX="CARGO_NET_OFFLINE=true "
else
    DOCKER_ENV=()
    HOST_ENV_PREFIX=""
fi

repo_cmd() {
    if [ "$ENGINE" = docker ]; then
        docker exec "${DOCKER_ENV[@]}" -w /workspace "$CONTAINER" bash -lc "$1"
    else
        ( cd "$REPO" && bash -lc "${HOST_ENV_PREFIX}$1" )
    fi
}

in_repo() { repo_cmd "$*"; }

# ---------- 发现 ----------
# 输出 "case名 arch1,arch2,..."，case 名相对 apps/starry
arch_map() {
    local d n a cfgs
    for d in "$REPO"/apps/starry/*/ "$REPO"/apps/starry/qemu/*/ "$REPO"/apps/starry/ebpf/*/; do
        [ -d "$d" ] || continue
        n="${d#"$REPO"/apps/starry/}"; n="${n%/}"
        cfgs=""
        for a in "${ARCHES[@]}"; do
            if [ -f "$d/qemu-$a.toml" ]; then cfgs="$cfgs,$a"; fi
        done
        if [ -n "$cfgs" ]; then printf '%s\t%s\n' "$n" "${cfgs#,}"; fi
    done | sort
}

# 默认 --all 会跑到的 app（已排除 apps/.ignore）
default_apps() {
    ensure_container
    in_repo "cargo xtask starry app list --kind qemu 2>/dev/null" \
        | awk -F'\t' 'NF>=2 {sub(/ prebuild$/, "", $2); print $2}' | sort -u
}

apps_for_arch() {
    local arch="$1" name arches
    while IFS=$'\t' read -r name arches; do
        case ",$arches," in *",$arch,"*) printf '%s\n' "$name" ;; esac
    done < <(arch_map)
}

# ---------- 子命令 ----------
cmd_check() {
    need_repo
    ensure_container
    info "仓库: $REPO"
    info "引擎: $ENGINE"
    in_repo 'set -e
        echo "cargo:  $(cargo --version)"
        echo "rustc:  $(rustc --version)"
        echo "node:   $(node --version)"
        echo "python: $(python3 --version)"
        for a in x86_64 aarch64 riscv64 loongarch64; do
            printf "qemu-system-%-12s %s\n" "$a" "$(command -v qemu-system-$a || echo MISSING)"
        done
        command -v debugfs >/dev/null && echo "debugfs: ok" || echo "debugfs: MISSING"
        echo "disk: $(df -h /workspace | tail -1)"
    '
    echo
    if in_repo '[ -x container/check-env.sh ]'; then
        info "运行 container/check-env.sh（完整工具链自检，约 1-2 分钟）"
        in_repo './container/check-env.sh' || warn "check-env.sh 未通过，缺工具；见上面输出"
    fi

    echo
    info "网络可达性（rootfs 镜像 registry 必须能访问）"
    in_repo 'for u in \
        https://raw.githubusercontent.com/rcore-os/tgosimages/refs/heads/main/registry/default.toml \
        https://github.com \
        https://registry.npmjs.org \
        https://dl-cdn.alpinelinux.org; do
        code=$(curl -sS -o /dev/null -w "%{http_code}" --max-time 10 "$u" 2>/dev/null) || code=ERR
        printf "  %-3s %s\n" "$code" "$u"
    done
    if curl -sS -o /dev/null --max-time 10 \
        https://raw.githubusercontent.com/rcore-os/tgosimages/refs/heads/main/registry/default.toml 2>/dev/null; then
        echo "  registry: OK"
    else
        echo "  registry: UNREACHABLE -> 设置 HTTPS_PROXY，或修改 tmp/axbuild/.image.toml 的 registry 指向可用镜像"
    fi
    '
}

cmd_list() {
    local arch=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --arch) arch="$2"; shift 2 ;;
            *) die "未知参数 $1" ;;
        esac
    done
    need_repo
    if [ -n "$arch" ]; then
        info "arch=$arch 可运行的 app（* = 需 -t 显式指定）"
        local defs; defs="$(default_apps)"
        for name in $(apps_for_arch "$arch"); do
            if grep -Fxq "$name" <<<"$defs"; then echo "  $name"; else echo "  $name *"; fi
        done
    else
        arch_map | awk -F'\t' '{printf "%-42s %s\n", $1, $2}'
    fi
}

# 单个 app
run_one() {
    local arch="$1" app="$2" log="$3"
    local rc=0
    local start=$SECONDS
    info "run [$arch] $app"
    if [ "${DRY_RUN:-0}" = 1 ]; then
        echo "    cargo xtask starry app qemu -t '$app' --arch $arch"
        return 0
    fi
    mkdir -p "$(dirname "$log")"
    if [ "$ENGINE" = docker ]; then
        timeout $((APP_TIMEOUT + 60)) docker exec "${DOCKER_ENV[@]}" -w /workspace "$CONTAINER" \
            bash -lc "cargo xtask starry app qemu -t '$app' --arch $arch" \
            >"$log" 2>&1 || rc=$?
    else
        ( cd "$REPO" && timeout "$APP_TIMEOUT" bash -lc "${HOST_ENV_PREFIX}cargo xtask starry app qemu -t '$app' --arch $arch" ) \
            >"$log" 2>&1 || rc=$?
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$arch" "$app" "$rc" "$((SECONDS - start))" "$log" >>"$SUMMARY"
    if [ "$rc" -eq 0 ]; then
        printf '  \033[1;32mPASS\033[0m %-40s %ss\n' "$app" "$((SECONDS - start))"
    else
        printf '  \033[1;31mFAIL\033[0m %-40s rc=%s %ss  log=%s\n' "$app" "$rc" "$((SECONDS - start))" "$log"
    fi
    return "$rc"
}

cmd_run() {
    local arch="all" mode="default" only="" 
    DRY_RUN=0
    local detach=0
    local -a fwd_args=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --arch) arch="$2"; fwd_args+=(--arch "$2"); shift 2 ;;
            --mode) mode="$2"; fwd_args+=(--mode "$2"); shift 2 ;;
            --only) only="$2"; fwd_args+=(--only "$2"); shift 2 ;;
            --dry-run) DRY_RUN=1; fwd_args+=(--dry-run); shift ;;
            --detach) detach=1; shift ;;
            *) die "未知参数 $1" ;;
        esac
    done
    need_repo

    # --detach：用 setsid+nohup 脱离终端后台运行，SSH 可安全退出
    if [ "$detach" = 1 ]; then
        local dlog="$LOG_ROOT/detach-$(date +%Y%m%d-%H%M%S).log"
        mkdir -p "$LOG_ROOT"
        setsid nohup "$0" run "${fwd_args[@]}" >"$dlog" 2>&1 </dev/null &
        local pid=$!
        info "已在后台启动（PID $pid），可安全退出 SSH"
        info "实时日志: tail -f $dlog"
        info "停止:     kill $pid"
        return 0
    fi

    ensure_container

    local arch_list=()
    if [ "$arch" = all ]; then arch_list=("${ARCHES[@]}"); else arch_list=("$arch"); fi

    case "$mode" in
        default|full|smoke) ;;
        *) die "--mode 只能是 default|full|smoke" ;;
    esac

    local stamp; stamp="$(date +%Y%m%d-%H%M%S)"
    local outdir="$LOG_ROOT/$stamp"
    SUMMARY="$outdir/summary.tsv"
    log_dir_arch() { printf '%s/%s' "$outdir" "$1"; }

    mkdir -p "$outdir"
    printf 'arch\tapp\trc\tseconds\tlog\n' >"$SUMMARY"
    info "日志目录: $outdir"

    local failed=0 defs="" a name
    defs="$(default_apps)"

    for a in "${arch_list[@]}"; do
        mkdir -p "$(log_dir_arch "$a")"

        # 1) 默认矩阵（--all 自带汇总与退出码）
        if [ "$mode" != "smoke" ] && [ -z "$only" ]; then
            info "[$a] 默认矩阵: cargo xtask starry app qemu --all --arch $a"
            local log="$outdir/$a/_default_all.log" rc=0 start=$SECONDS
            if [ "$DRY_RUN" = 1 ]; then
                echo "    cargo xtask starry app qemu --all --arch $a"
            else
                if [ "$ENGINE" = docker ]; then
                    docker exec "${DOCKER_ENV[@]}" -w /workspace "$CONTAINER" \
                        bash -lc "cargo xtask starry app qemu --all --arch $a" >"$log" 2>&1 || rc=$?
                else
                    ( cd "$REPO" && bash -lc "${HOST_ENV_PREFIX}cargo xtask starry app qemu --all --arch $a" ) >"$log" 2>&1 || rc=$?
                fi
                printf '%s\t%s\t%s\t%s\t%s\n' "$a" "__default_all__" "$rc" "$((SECONDS - start))" "$log" >>"$SUMMARY"
                if [ "$rc" -eq 0 ]; then
                    printf '  \033[1;32mPASS\033[0m %-40s %ss\n' "__default_all__" "$((SECONDS - start))"
                else
                    printf '  \033[1;31mFAIL\033[0m %-40s rc=%s  log=%s\n' "__default_all__" "$rc" "$log"
                    failed=$((failed + 1))
                fi
            fi
        fi

        if [ "$mode" = default ] && [ -z "$only" ]; then continue; fi

        # 2) 逐个跑（full = 默认集之外；smoke = 固定子集）
        local list=""
        if [ "$mode" = full ]; then
            list="$(comm -23 <(apps_for_arch "$a") <(printf '%s\n' "$defs"))"
        else
            list="cpu-concurrency
qemu/syscall-test
qemu/busybox
qemu/inotifywait
posix-mqueue
python-lang
node-lang
glibc-dynamic-smoke
musl-dynamic-smoke"
        fi

        if [ -n "$only" ]; then
            list="$(printf '%s\n' "$only" | tr ',' '\n')"
        fi

        while IFS= read -r name; do
            [ -n "$name" ] || continue
            grep -Fxq "$name" <<<"$(apps_for_arch "$a")" || { warn "[$a] 跳过 $name：没有 qemu-$a.toml"; continue; }
            if [ "$name" = gdb-smoke ] && gdb_smoke_skipped; then
                local safe; safe="$(printf '%s' "$name" | tr '/' '_')"
                local log="$(log_dir_arch "$a")/$safe.log"
                printf 'SKIP\t%d\t%s\n' 0 "$log" >"$log"
                printf '%s\t%s\tSKIP\t0\t%s\n' "$a" "$name" "$log" >>"$SUMMARY"
                printf '  \033[1;33mSKIP\033[0m %-40s host 引擎且非 root，需 root/docker 权限\n' "$name"
                continue
            fi
            local safe; safe="$(printf '%s' "$name" | tr '/' '_')"
            run_one "$a" "$name" "$(log_dir_arch "$a")/$safe.log" || failed=$((failed + 1))
        done <<<"$list"
    done

    echo
    info "汇总（$SUMMARY）"
    column -t -s $'\t' "$SUMMARY" 2>/dev/null || cat "$SUMMARY"
    echo
    if [ "$failed" -eq 0 ]; then
        printf '\033[1;32m全部通过\033[0m\n'
    else
        printf '\033[1;31m失败 %d 项\033[0m\n' "$failed"
    fi
    return "$failed"
}

cmd_board() {
    need_repo
    ensure_container
    local t="" b="" cfg="" server="" port="" extra=""
    while [ $# -gt 0 ]; do
        case "$1" in
            -t|--test-case) t="$2"; shift 2 ;;
            -b|--board-type) b="$2"; shift 2 ;;
            --board-config) cfg="$2"; shift 2 ;;
            --server) server="$2"; shift 2 ;;
            --port) port="$2"; shift 2 ;;
            --linux-stage) extra="--linux-stage"; shift ;;
            *) die "未知参数 $1" ;;
        esac
    done
    [ -n "$t" ] || die "board 需要 -t <case>"
    local cmd="cargo xtask starry app board -t '$t'"
    if [ -n "$b" ]; then cmd="$cmd -b '$b'"; fi
    if [ -n "$cfg" ]; then cmd="$cmd --board-config '$cfg'"; fi
    if [ -n "$server" ]; then cmd="$cmd --server '$server'"; fi
    if [ -n "$port" ]; then cmd="$cmd --port $port"; fi
    if [ -n "$extra" ]; then cmd="$cmd $extra"; fi
    info "执行: $cmd"
    in_repo "$cmd"
}

usage() { sed -n '2,40p' "$0" | sed -n '/^#/p' | sed 's/^# \{0,1\}//'; }

main() {
    local cmd="${1:-}"; shift || true
    case "$cmd" in
        check) cmd_check ;;
        list) cmd_list "$@" ;;
        run) cmd_run "$@" ;;
        board) cmd_board "$@" ;;
        ""|-h|--help|help) usage ;;
        *) die "未知子命令: $cmd" ;;
    esac
}

main "$@"
