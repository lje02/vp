#!/usr/bin/env bash
# docker-mgr.sh — Docker 安装 / 更新 / 容器管理脚本
# 用法: sudo bash docker-mgr.sh

set -uo pipefail

# ─── 颜色 ────────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GRN='\033[0;32m'; YLW='\033[0;33m'
CYN='\033[0;36m'; BLD='\033[1m';    RST='\033[0m'

DOCKER_PKGS=(docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin)

# ─── 工具函数 ─────────────────────────────────────────────────────────────────
info()  { echo -e "${CYN}[INFO]${RST}  $*"; }
ok()    { echo -e "${GRN}[OK]${RST}    $*"; }
warn()  { echo -e "${YLW}[WARN]${RST}  $*"; }
err()   { echo -e "${RED}[ERR]${RST}   $*" >&2; }
hr()    { echo -e "${BLD}────────────────────────────────────────────────────${RST}"; }

# 读取输入；遇到 EOF 直接退出，避免菜单死循环
ask()     { read -rp "$1" "$2" || { echo; exit 0; }; }
pause()   { local _p; ask $'\n按 Enter 返回...' _p; }
confirm() { local yn; ask "$1 [y/N]: " yn; [[ "$yn" =~ ^[Yy]$ ]]; }
fail()    { err "$*"; pause; return 1; }

need_root() { [[ $EUID -eq 0 ]] || fail "此操作需要 root，请用 sudo 运行脚本"; }

need_docker() {
    command -v docker &>/dev/null || { fail "Docker 未安装"; return 1; }
    docker info &>/dev/null || fail "无法连接 Docker (服务未启动，或当前用户没有权限)"
}

os_field() ( . /etc/os-release && echo "${!1:-}" )

# ─── Docker 安装 ──────────────────────────────────────────────────────────────
install_apt() {
    local os=$1 codename arch
    codename=$(os_field VERSION_CODENAME)
    apt-get update -qq &&
    apt-get install -y -qq ca-certificates curl &&
    install -m 0755 -d /etc/apt/keyrings &&
    curl -fsSL "https://download.docker.com/linux/${os}/gpg" -o /etc/apt/keyrings/docker.asc &&
    chmod a+r /etc/apt/keyrings/docker.asc &&
    arch=$(dpkg --print-architecture) &&
    echo "deb [arch=${arch} signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/${os} ${codename} stable" \
        > /etc/apt/sources.list.d/docker.list &&
    apt-get update -qq &&
    apt-get install -y "${DOCKER_PKGS[@]}"
}

install_dnf() {
    local repo=centos
    [[ $1 == fedora || $1 == rhel ]] && repo=$1
    { command -v curl &>/dev/null || dnf -y install curl; } &&
    curl -fsSL "https://download.docker.com/linux/${repo}/docker-ce.repo" \
        -o /etc/yum.repos.d/docker-ce.repo &&
    dnf -y install "${DOCKER_PKGS[@]}"
}

install_generic() {
    local tmp rc
    tmp=$(mktemp) || return 1
    curl -fsSL https://get.docker.com -o "$tmp" && sh "$tmp"
    rc=$?
    rm -f "$tmp"
    return $rc
}

install_docker() {
    need_root || return
    if command -v docker &>/dev/null; then
        warn "Docker 已安装: $(docker --version)"
        pause
        return
    fi

    local os
    os=$(os_field ID)
    info "发行版: $os"

    case "$os" in
        ubuntu|debian) install_apt "$os" ;;
        centos|rhel|fedora|rocky|almalinux) install_dnf "$os" ;;
        *) info "尝试官方通用脚本安装..."; install_generic ;;
    esac || { fail "安装失败，请查看上面的错误信息"; return; }

    systemctl enable --now docker || { fail "已安装，但服务启动失败"; return; }
    ok "Docker 安装完成: $(docker --version)"

    if [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != root ]]; then
        warn "docker 组的权限基本等同于 root"
        if confirm "将 $SUDO_USER 加入 docker 组?"; then
            usermod -aG docker "$SUDO_USER" && ok "已加入 (重新登录后生效)" || warn "加入失败"
        fi
    fi
    pause
}

# ─── Docker 更新 ──────────────────────────────────────────────────────────────
update_docker() {
    need_root || return
    command -v docker &>/dev/null || { fail "Docker 未安装"; return; }
    info "当前版本: $(docker --version)"
    warn "更新会重启 Docker，运行中的容器可能中断"
    confirm "继续?" || return

    local os
    os=$(os_field ID)
    case "$os" in
        ubuntu|debian)
            apt-get update -qq &&
            apt-get install -y --only-upgrade "${DOCKER_PKGS[@]}" ;;
        centos|rhel|fedora|rocky|almalinux)
            dnf -y upgrade "${DOCKER_PKGS[@]}" ;;
        *) warn "不支持自动更新，请手动更新"; pause; return ;;
    esac || { fail "更新失败"; return; }

    systemctl restart docker || { fail "Docker 重启失败"; return; }
    ok "更新完成: $(docker --version)"
    pause
}

# ─── 容器列表 ─────────────────────────────────────────────────────────────────
list_containers() {
    need_docker || return
    hr
    echo -e "${BLD}所有容器${RST}"
    hr
    docker ps -a --format "table {{.ID}}\t{{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}"
    pause
}

# ─── 容器操作 ─────────────────────────────────────────────────────────────────
container_state() {
    docker inspect --format '{{.State.Status}}' "$1" 2>/dev/null || echo "已删除"
}

pick_container() {
    local -a names
    local i idx
    mapfile -t names < <(docker ps -a --format '{{.Names}}')
    [[ ${#names[@]} -eq 0 ]] && { warn "没有容器"; return 1; }

    echo ""
    for i in "${!names[@]}"; do
        printf "  %2d) %-30s %s\n" "$((i+1))" "${names[i]}" "$(container_state "${names[i]}")"
    done
    echo ""
    ask "选择要操作的容器 [1-${#names[@]}]: " idx
    [[ "$idx" =~ ^[0-9]+$ ]] && (( 10#$idx >= 1 && 10#$idx <= ${#names[@]} )) \
        || { warn "无效选择"; return 1; }
    CNAME="${names[10#$idx-1]}"
}

enter_shell() {
    local s
    for s in bash sh ash; do
        if docker exec "$CNAME" "$s" -c true &>/dev/null; then
            docker exec -it "$CNAME" "$s"
            return 0
        fi
    done
    warn "无法进入容器 (容器未运行，或镜像内没有 shell)"
}

show_logs() {
    local lines
    ask "行数 [默认100]: " lines
    lines=${lines:-100}
    [[ "$lines" =~ ^[0-9]+$ ]] || { warn "请输入数字"; return; }
    info "按 Ctrl+C 停止查看"
    trap ':' INT      # Ctrl+C 只结束 docker logs，不退出脚本
    docker logs --tail "$lines" -f "$CNAME" || true
    trap - INT
}

container_ops() {
    need_docker || return
    pick_container || { pause; return; }
    local st op

    while true; do
        st=$(container_state "$CNAME")
        echo ""
        hr
        echo -e "${BLD}容器: ${CYN}${CNAME}${RST}  状态: ${YLW}${st}${RST}"
        hr
        echo "  1) 启动        2) 停止        3) 重启"
        echo "  4) 删除        5) 进入 Shell  6) 查看日志"
        echo "  7) 详细信息    8) 暂停/恢复   0) 返回"
        echo ""
        ask "操作: " op
        case "$op" in
            1) docker start   "$CNAME" && ok "已启动" || warn "启动失败" ;;
            2) docker stop    "$CNAME" && ok "已停止" || warn "停止失败" ;;
            3) docker restart "$CNAME" && ok "已重启" || warn "重启失败" ;;
            4) if confirm "确认删除 $CNAME? (运行中也会强制删除)"; then
                   if docker rm -f "$CNAME"; then ok "已删除"; pause; return; fi
                   warn "删除失败"
               fi ;;
            5) enter_shell ;;
            6) show_logs ;;
            7) if command -v less &>/dev/null; then docker inspect "$CNAME" | less
               else docker inspect "$CNAME"; fi ;;
            8) if [[ "$st" == "paused" ]]; then
                   docker unpause "$CNAME" && ok "已恢复" || warn "恢复失败"
               else
                   docker pause "$CNAME" && ok "已暂停" || warn "暂停失败"
               fi ;;
            0) return ;;
            *) warn "无效输入" ;;
        esac
    done
}

# ─── 镜像管理 ─────────────────────────────────────────────────────────────────
image_mgr() {
    need_docker || return
    local op img
    while true; do
        hr
        echo -e "${BLD}镜像管理${RST}"
        hr
        echo "  1) 列出镜像    2) 拉取镜像    3) 删除镜像"
        echo "  4) 清理悬空镜像              0) 返回"
        echo ""
        ask "操作: " op
        case "$op" in
            1) docker images; pause ;;
            2) ask "镜像名[:tag]: " img
               [[ -z "$img" ]] && continue
               docker pull "$img" && ok "拉取完成" || warn "拉取失败"
               pause ;;
            3) docker images --format "table {{.ID}}\t{{.Repository}}:{{.Tag}}\t{{.Size}}"
               echo ""
               ask "镜像 ID 或名称: " img
               [[ -z "$img" ]] && continue
               docker rmi "$img" && ok "已删除" || warn "删除失败，可能正被容器使用"
               pause ;;
            4) docker image prune -f && ok "清理完成" || warn "清理失败"; pause ;;
            0) return ;;
            *) warn "无效输入" ;;
        esac
    done
}

# ─── 系统信息 / 清理 ──────────────────────────────────────────────────────────
sys_info() {
    need_docker || return
    hr
    echo -e "${BLD}Docker 系统信息${RST}"
    hr
    docker version
    echo ""
    docker system df
    pause
}

sys_prune() {
    need_docker || return
    echo ""
    warn "将清理: 已停止容器、悬空镜像、未使用网络、构建缓存、未使用的匿名 volume"
    warn "Docker 23 之前的版本还会删除未使用的命名 volume"
    confirm "确认?" || return
    docker system prune -f --volumes && ok "清理完成" || warn "清理时发生错误"
    pause
}

# ─── 主菜单 ───────────────────────────────────────────────────────────────────
main_menu() {
    local opt
    while true; do
        clear 2>/dev/null || true
        hr
        echo -e "  ${BLD}🐳  Docker 管理脚本${RST}"
        hr
        echo "  1) 安装 Docker"
        echo "  2) 更新 Docker"
        echo "  3) 容器列表"
        echo "  4) 容器操作 (启/停/删/日志/Shell)"
        echo "  5) 镜像管理"
        echo "  6) 系统信息"
        echo "  7) 系统清理 (prune)"
        echo "  0) 退出"
        hr
        ask "选择: " opt
        case "$opt" in
            1) install_docker ;;
            2) update_docker ;;
            3) list_containers ;;
            4) container_ops ;;
            5) image_mgr ;;
            6) sys_info ;;
            7) sys_prune ;;
            0) echo "Bye."; exit 0 ;;
            *) warn "无效输入"; sleep 1 ;;
        esac
    done
}

main_menu
