#!/usr/bin/env bash
# hermes-tg.sh — 在 VPS 上部署 / 管理 Hermes Agent + Telegram 网关
#
# 功能：创建专用非 root 用户 → 安装 Hermes → 写入 Telegram/模型配置
#       → 管理 model_aliases 多模型共存 → 注册 systemd 服务（开机自启、崩溃重启）
#       → 状态/日志/更新/卸载
#
# 用法：
#   sudo ./hermes-tg.sh            # 交互菜单
#   sudo ./hermes-tg.sh deploy     # 一键部署
#   sudo ./hermes-tg.sh config|aliases|service|status|logs|restart|update|backup|clean|uninstall

set -uo pipefail

HERMES_USER="${HERMES_USER:-hermes}"
SERVICE="hermes-gateway"
UNIT="/etc/systemd/system/${SERVICE}.service"
INSTALL_URL="https://hermes-agent.nousresearch.com/install.sh"
# 官方安装器：--non-interactive 跳过需要输入的阶段（setup 向导、网关配置/用户级服务注册）
INSTALL_ARGS="${INSTALL_ARGS:---non-interactive --skip-setup}"

R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; C=$'\e[36m'; N=$'\e[0m'
info() { echo -e "${G}[+]${N} $*"; }
warn() { echo -e "${Y}[!]${N} $*"; }
err()  { echo -e "${R}[x]${N} $*" >&2; }
ask()  { local p="$1" d="${2:-}" v; read -rp "$p${d:+ [$d]}: " v; echo "${v:-$d}"; }
confirm() { local v; read -rp "$1 [y/N]: " v; [[ "$v" =~ ^[Yy]$ ]]; }
pause() { read -rp "按回车继续..." _; }

need_root() {
    [[ $EUID -eq 0 ]] || { err "请用 root 或 sudo 运行"; exit 1; }
    command -v systemctl >/dev/null || { err "需要 systemd"; exit 1; }
    command -v runuser   >/dev/null || { err "需要 runuser（util-linux）"; exit 1; }
}

# ---------- 路径 & 以服务用户身份执行 ----------
# 用户不存在时返回失败，避免路径退化成 /.hermes
home_dir() {
    local h; h="$(getent passwd "$HERMES_USER" | cut -d: -f6)"
    [[ -n "$h" ]] || return 1
    echo "$h"
}
user_exists() { id "$HERMES_USER" &>/dev/null; }
env_file()    { local h; h="$(home_dir)" || return 1; echo "$h/.hermes/.env"; }
config_file() { local h; h="$(home_dir)" || return 1; echo "$h/.hermes/config.yaml"; }
unit_exists() { [[ -f "$UNIT" ]]; }

# 固定 HOME / HERMES_HOME，保证 root 运行时配置也落在服务用户目录
as_user() {
    local h; h="$(home_dir)" || { err "用户 $HERMES_USER 不存在"; return 1; }
    runuser -u "$HERMES_USER" -- env -C "$h" \
        HOME="$h" USER="$HERMES_USER" LOGNAME="$HERMES_USER" \
        HERMES_HOME="$h/.hermes" \
        PATH="$h/.local/bin:$h/.hermes/hermes-agent/venv/bin:/usr/local/bin:/usr/bin:/bin" \
        "$@"
}

hermes_bin() {
    local h b; h="$(home_dir)" || return 1
    b="$(as_user bash -c 'command -v hermes' 2>/dev/null || true)"
    [[ -n "$b" && -x "$b" ]] && { echo "$b"; return; }
    for b in "$h/.local/bin/hermes" "$h/.hermes/hermes-agent/venv/bin/hermes" /usr/local/bin/hermes; do
        [[ -x "$b" ]] && { echo "$b"; return; }
    done
    return 1
}

# ---------- .env 读写（原子替换 + 安全转义） ----------
# 只含安全字符的值原样写入；否则用单引号包裹，转义 \ 和 '
# （# $ 空格 引号 等都能被 dotenv 当作字面量读取）
quote_val() {
    local v="$1"
    if [[ "$v" =~ ^[A-Za-z0-9_./:@+=,-]*$ ]]; then
        printf '%s' "$v"
    else
        v="${v//\\/\\\\}"
        v="${v//\'/\\\'}"
        printf "'%s'" "$v"
    fi
}

# env_write KEY LINE   —— LINE 为空表示删除该键；写临时文件后 mv，原子替换
env_write() {
    local key="$1" line="$2" f dir tmp
    f="$(env_file)" || { err "用户 $HERMES_USER 不存在"; return 1; }
    dir="$(dirname "$f")"
    install -d -m 700 -o "$HERMES_USER" -g "$HERMES_USER" "$dir" || return 1
    [[ -f "$f" ]] || install -m 600 -o "$HERMES_USER" -g "$HERMES_USER" /dev/null "$f"
    tmp="$(mktemp "$dir/.env.XXXXXX")" || return 1
    KEY="$key" LINE="$line" awk '
        BEGIN { k = ENVIRON["KEY"] "="; l = ENVIRON["LINE"]; seen = 0 }
        index($0, k) == 1 { if (!seen && l != "") print l; seen = 1; next }
        { print }
        END { if (!seen && l != "") print l }
    ' "$f" > "$tmp" || { rm -f "$tmp"; return 1; }
    chown "$HERMES_USER:$HERMES_USER" "$tmp"; chmod 600 "$tmp"
    mv -f "$tmp" "$f"
}
set_env() {
    [[ "$2" == *$'\n'* ]] && { err "$1 的值不能包含换行"; return 1; }
    env_write "$1" "$1=$(quote_val "$2")"
}
unset_env() { env_write "$1" ""; }

get_env() {
    local f v
    f="$(env_file)" || return 0
    [[ -f "$f" ]] || return 0
    v="$(grep -m1 -- "^$1=" "$f")" || return 0
    v="${v#*=}"
    if [[ ${#v} -ge 2 && "$v" == \'*\' ]]; then
        v="${v:1:${#v}-2}"
        v="${v//\\\'/\'}"
        v="${v//\\\\/\\}"
    fi
    printf '%s' "$v"
}

# ---------- 1. 用户 & 依赖 ----------
ensure_user() {
    if ! user_exists; then
        info "创建专用用户 $HERMES_USER"
        useradd -m -s /bin/bash "$HERMES_USER" || { err "创建用户失败"; return 1; }
    fi
    if command -v apt-get >/dev/null; then
        info "安装基础依赖 (curl git ca-certificates)"
        DEBIAN_FRONTEND=noninteractive apt-get update -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl git ca-certificates >/dev/null
    else
        warn "非 apt 系统，请确认已安装 curl / git"
    fi
}

# ---------- 2. 安装 Hermes ----------
# 官方安装器可能注册「用户级」systemd 服务；它与本脚本的系统级服务同时
# 长轮询同一个 Bot，会触发 Telegram 409 Conflict。这里统一清掉用户级服务。
disable_user_gateway() {
    local h uid udir f name
    h="$(home_dir)" || return 0
    uid="$(id -u "$HERMES_USER")"
    udir="$h/.config/systemd/user"
    loginctl disable-linger "$HERMES_USER" 2>/dev/null || true
    if [[ -d "$udir" ]]; then
        for f in "$udir"/hermes-gateway*.service; do
            [[ -e "$f" ]] || continue
            name="${f##*/}"
            if [[ -d "/run/user/$uid" ]]; then
                runuser -u "$HERMES_USER" -- env XDG_RUNTIME_DIR="/run/user/$uid" \
                    systemctl --user disable --now "$name" >/dev/null 2>&1 || true
            fi
            rm -f "$f"
            warn "已移除用户级服务 $name（避免与系统服务重复轮询）"
        done
        find "$udir" -lname '*hermes-gateway*' -delete 2>/dev/null || true
    fi
    # 清掉手动/用户级遗留的网关进程（此时系统服务应已停止）
    pkill -u "$HERMES_USER" -f 'hermes.* gateway' 2>/dev/null || true
}

install_hermes() {
    local tmp
    tmp="$(mktemp /tmp/hermes-install.XXXXXX)" || { err "无法创建临时文件"; return 1; }
    info "下载官方安装脚本"
    curl -fsSL "$INSTALL_URL" -o "$tmp" || { err "下载失败，检查网络"; rm -f "$tmp"; return 1; }
    chmod 755 "$tmp"
    if confirm "先查看安装脚本内容再执行？（推荐）"; then
        ${PAGER:-less} "$tmp"
        confirm "确认执行？" || { warn "已取消"; rm -f "$tmp"; return 1; }
    fi
    info "以 $HERMES_USER 身份非交互安装（参数：$INSTALL_ARGS）"
    # shellcheck disable=SC2086
    as_user bash "$tmp" $INSTALL_ARGS
    local rc=$?
    rm -f "$tmp"
    [[ $rc -eq 0 ]] || warn "安装器退出码 $rc，请检查上面的输出"
    if hermes_bin >/dev/null; then
        info "Hermes 已安装：$(hermes_bin)"
    else
        err "未找到 hermes 可执行文件，请检查上面的安装输出"; return 1
    fi
    # 安装器可能已经起了用户级网关；若系统服务在运行，先停掉再清理，最后由调用方重启
    local was_active=0
    systemctl is-active --quiet "$SERVICE" 2>/dev/null && was_active=1
    [[ $was_active -eq 1 ]] && systemctl stop "$SERVICE"
    disable_user_gateway
    [[ $was_active -eq 1 ]] && systemctl start "$SERVICE"
    return 0
}

# ---------- 3. 配置 & model_aliases 共存管理 ----------
valid_token() { [[ "$1" =~ ^[0-9]+:[A-Za-z0-9_-]{20,}$ ]]; }
valid_ids()   { [[ "$1" =~ ^[0-9]+(,[0-9]+)*$ ]]; }
valid_alias() { [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]; }
valid_env_k() { [[ "$1" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; }

# Token 通过 curl 配置文件走 stdin，不出现在进程列表里
check_token() {
    printf 'url = "https://api.telegram.org/bot%s/getMe"\n' "$1" \
        | curl -fsS --max-time 10 -K - -o /dev/null 2>/dev/null
}

# 原子更新 config.yaml 中的 model_aliases: 段落（替换同名别名或删除别名）
# 用法：alias_yaml_upsert <alias> <model> <provider> <base_url> <key_env>
alias_yaml_upsert() {
    local al="$1" md="$2" pv="$3" bu="$4" ke="$5"
    local cfg dir tmp
    cfg="$(config_file)" || { err "用户 $HERMES_USER 不存在"; return 1; }
    dir="$(dirname "$cfg")"
    install -d -m 700 -o "$HERMES_USER" -g "$HERMES_USER" "$dir" || return 1
    [[ -f "$cfg" ]] || install -m 600 -o "$HERMES_USER" -g "$HERMES_USER" /dev/null "$cfg"
    tmp="$(mktemp "$dir/config.yaml.XXXXXX")" || return 1

    AL="$al" MD="$md" PV="$pv" BU="$bu" KE="$ke" awk '
    function print_entry() {
        print "  " ENVIRON["AL"] ":"
        print "    model: " ENVIRON["MD"]
        print "    provider: " ENVIRON["PV"]
        print "    base_url: " ENVIRON["BU"]
        print "    key_env: " ENVIRON["KE"]
    }
    BEGIN {
        in_aliases = 0
        has_aliases = 0
        skip_target = 0
        target_prefix = "  " ENVIRON["AL"] ":"
    }
    /^model_aliases:[[:space:]]*$/ {
        in_aliases = 1
        has_aliases = 1
        skip_target = 0
        print
        next
    }
    in_aliases == 1 {
        # 顶层新段落开始（非空行且无前导空格）
        if ($0 ~ /^[^[:space:]#]/) {
            print_entry()
            in_aliases = 0
            skip_target = 0
            print
            next
        }
        # 遇到二级别名键（恰好 2 个空格缩进）
        if ($0 ~ /^  [^[:space:]#]/) {
            if (index($0, target_prefix) == 1) {
                skip_target = 1
                next
            } else {
                skip_target = 0
                print
                next
            }
        }
        if (skip_target == 1) {
            next
        }
        print
        next
    }
    { print }
    END {
        if (in_aliases == 1) {
            print_entry()
        } else if (has_aliases == 0) {
            print ""
            print "model_aliases:"
            print_entry()
        }
    }
    ' "$cfg" > "$tmp" || { rm -f "$tmp"; return 1; }

    chown "$HERMES_USER:$HERMES_USER" "$tmp"; chmod 600 "$tmp"
    mv -f "$tmp" "$cfg"
}

# 从 config.yaml 的 model_aliases: 中删除指定别名；若删空则一并清理段头
alias_yaml_delete() {
    local al="$1" cfg dir tmp
    cfg="$(config_file)" || { err "用户 $HERMES_USER 不存在"; return 1; }
    [[ -f "$cfg" ]] || { warn "未找到 $cfg"; return 1; }
    dir="$(dirname "$cfg")"
    tmp="$(mktemp "$dir/config.yaml.XXXXXX")" || return 1

    AL="$al" awk '
    BEGIN {
        in_aliases = 0
        skip_target = 0
        target_prefix = "  " ENVIRON["AL"] ":"
    }
    /^model_aliases:[[:space:]]*$/ {
        in_aliases = 1
        skip_target = 0
        print
        next
    }
    in_aliases == 1 {
        if ($0 ~ /^[^[:space:]#]/) {
            in_aliases = 0
            skip_target = 0
            print
            next
        }
        if ($0 ~ /^  [^[:space:]#]/) {
            if (index($0, target_prefix) == 1) {
                skip_target = 1
                next
            } else {
                skip_target = 0
                print
                next
            }
        }
        if (skip_target == 1) {
            next
        }
        print
        next
    }
    { print }
    ' "$cfg" > "$tmp" || { rm -f "$tmp"; return 1; }

    # 如果 model_aliases: 下已没有任何条目，顺带清理空段头
    awk '
    /^model_aliases:[[:space:]]*$/ { buf = $0; has_header = 1; next }
    has_header == 1 {
        if ($0 ~ /^[[:space:]]*$/) { buf = buf "\n" $0; next }
        if ($0 ~ /^  [^[:space:]#]/) { print buf; print $0; has_header = 0; next }
        # 遇到下一个顶层键，说明 model_aliases 已空，丢弃段头
        has_header = 0
        print $0
        next
    }
    { print }
    ' "$tmp" > "$tmp.clean" && mv -f "$tmp.clean" "$tmp"

    chown "$HERMES_USER:$HERMES_USER" "$tmp"; chmod 600 "$tmp"
    mv -f "$tmp" "$cfg"
}

# 打印当前 config.yaml 中的 model_aliases
list_aliases() {
    local cfg; cfg="$(config_file)" || return 1
    if [[ ! -f "$cfg" ]] || ! grep -q '^model_aliases:' "$cfg"; then
        echo "  （暂无已配置的 model_aliases）"
        return 0
    fi
    awk '
    /^model_aliases:[[:space:]]*$/ { flag = 1; next }
    flag && /^[^[:space:]#]/ { exit }
    flag && /^[[:space:]]*[^[:space:]#]/ { print "  " $0 }
    ' "$cfg"
}

# 新增/更新一个模型别名（同时写入 .env Key 与 config.yaml 的 model_aliases）
add_or_update_alias() {
    local kind al u m ke k default_al default_u default_m default_ke pv
    echo -e "${C}—— 添加 / 更新模型别名（用于 Telegram /model <别名> 切换） ——${N}"
    echo "1) Google Gemini 原生端点（provider=gemini）"
    echo "2) 自定义 OpenAI 兼容端点（provider=custom）"
    kind="$(ask "端点类型" 1)"
    case "$kind" in
        1)
            pv="gemini"
            default_al="gemini-flash"
            default_u="https://generativelanguage.googleapis.com/v1beta"
            default_m="gemini-3.7-flash"
            default_ke="GEMINI_API_KEY"
            ;;
        2)
            pv="custom"
            default_al="proxy-gpt"
            default_u="https://api.example.com/v1"
            default_m="gpt-5"
            default_ke="OPENAI_API_KEY"
            ;;
        *) err "无效选项"; return 1 ;;
    esac

    while true; do
        al="$(ask "别名（Telegram 里发 /model <别名> 时使用，仅限字母/数字/._-）" "$default_al")"
        valid_alias "$al" && break
        err "别名只能包含字母、数字、点、下划线或短横线"
    done

    u="$(ask "Base URL" "$default_u")"
    if [[ ! "$u" =~ ^https?://[^[:space:]]+$ ]]; then
        err "Base URL 必须以 http:// 或 https:// 开头"; return 1
    fi

    m="$(ask "模型名称（model id）" "$default_m")"
    [[ -n "$m" ]] || { err "模型名称不能为空"; return 1; }

    while true; do
        ke="$(ask "绑定的 .env 环境变量名（多个中转站可用不同变量名，如 PROXY2_API_KEY）" "$default_ke")"
        valid_env_k "$ke" && break
        err "环境变量名格式无效（必须以字母或下划线开头，仅含字母/数字/下划线）"
    done

    local existing_k
    existing_k="$(get_env "$ke")"
    if [[ -n "$existing_k" ]]; then
        read -rsp "API Key（留空则沿用 .env 中已有的 $ke）: " k; echo
        if [[ -n "$k" ]]; then
            set_env "$ke" "$k" || return 1
        else
            info "已沿用 .env 中现有的 $ke"
        fi
    else
        read -rsp "API Key（不回显）: " k; echo
        [[ -n "$k" ]] || { err "API Key 不能为空"; return 1; }
        set_env "$ke" "$k" || return 1
    fi

    alias_yaml_upsert "$al" "$m" "$pv" "$u" "$ke" || { err "写入 config.yaml 失败"; return 1; }
    info "已保存别名 [$al] -> model=$m, provider=$pv, base_url=$u, key_env=$ke"
    info "在 Telegram 中发送：/model $al  或  /model $al --global"

    if confirm "是否同时将 [$al] 设为默认主模型（model: 段）？"; then
        local hb
        if hb="$(hermes_bin)"; then
            as_user "$hb" config set model.provider "$pv"                 && as_user "$hb" config set model.base_url "$u"                 && as_user "$hb" config set model.default "$m"                 && info "已同步更新主模型为 $m ($pv)"                 || warn "更新主模型失败，请手动检查 config.yaml"
        else
            warn "未找到 hermes 可执行文件，跳过主模型同步"
        fi
    fi
}

# 删除模型别名（可选同时删除绑定的 .env Key）
delete_alias() {
    local cfg al ke
    cfg="$(config_file)" || { err "用户 $HERMES_USER 不存在"; return 1; }
    echo -e "${C}—— 当前已配置的模型别名 ——${N}"
    list_aliases
    echo
    al="$(ask "输入要删除的别名名称（留空取消）")"
    [[ -n "$al" ]] || return 0
    valid_alias "$al" || { err "别名格式无效"; return 1; }

    # 提取该别名绑定的 key_env，方便提示是否一并清理
    ke=""
    if [[ -f "$cfg" ]]; then
        ke="$(AL="$al" awk '
        BEGIN { in_a = 0; in_t = 0; tp = "  " ENVIRON["AL"] ":" }
        /^model_aliases:[[:space:]]*$/ { in_a = 1; next }
        in_a && /^[^[:space:]#]/ { exit }
        in_a && /^  [^[:space:]#]/ {
            if (index($0, tp) == 1) { in_t = 1; next }
            else if (in_t) { exit }
        }
        in_t && /^[[:space:]]+key_env:/ { sub(/^[[:space:]]+key_env:[[:space:]]*/, ""); print; exit }
        ' "$cfg")"
    fi

    alias_yaml_delete "$al" || return 1
    info "已从 config.yaml 移除别名 [$al]"

    if [[ -n "$ke" ]]; then
        if confirm "是否同时从 .env 中删除该别名绑定的密钥 $ke？（若其他别名共用请选 N）"; then
            unset_env "$ke" && info "已从 .env 移除 $ke"
        fi
    fi
}

# 管理 model_aliases 交互子菜单
manage_aliases() {
    user_exists || { err "用户 $HERMES_USER 不存在，请先部署"; return 1; }
    local changed=0
    while true; do
        echo
        echo -e "${C}===== 多模型共存管理（model_aliases） =====${N}"
        echo "当前已配置的模型别名："
        list_aliases
        echo "-------------------------------------------"
        echo " 1) 添加 / 更新模型别名（Gemini 或自定义端点）"
        echo " 2) 删除指定模型别名"
        echo " 3) 查看完整 model / model_aliases 配置"
        echo " 0) 返回"
        case "$(ask "选择")" in
            1) add_or_update_alias && changed=1 ;;
            2) delete_alias && changed=1 ;;
            3)
                local cfg; cfg="$(config_file)"
                if [[ -f "$cfg" ]]; then
                    echo -e "${C}--- $(config_file) ---${N}"
                    awk '/^(model|model_aliases):/{flag=1; print; next} flag && /^[[:space:]]/{print; next} flag{flag=0}' "$cfg"
                else
                    warn "未找到 $cfg"
                fi
                ;;
            0) break ;;
        esac
    done
    if [[ $changed -eq 1 ]] && unit_exists; then
        if confirm "配置已变更，是否立即重启 $SERVICE 使新别名生效？"; then
            do_restart
        fi
    fi
}

# Google Gemini 原生 API：provider=gemini，Key 放 .env 的 GEMINI_API_KEY
configure_gemini() {
    local u m k hb
    hb="$(hermes_bin)" || { err "找不到 hermes，请先安装"; return 1; }
    u="$(ask "Base URL" "https://generativelanguage.googleapis.com/v1beta")"
    m="$(ask "Gemini 模型名称（如 gemini-3.7-flash / gemini-2.5-pro）" "gemini-3.7-flash")"
    read -rsp "Gemini API Key（不回显）: " k; echo
    if [[ ! "$u" =~ ^https?://[^[:space:]]+$ ]]; then err "Base URL 必须以 http:// 或 https:// 开头"; return 1; fi
    if [[ -z "$m" || -z "$k" ]]; then err "模型名称和 API Key 都不能为空"; return 1; fi
    set_env GEMINI_API_KEY "$k" || return 1
    unset_env OPENAI_BASE_URL   # 避免残留旧配置干扰
    as_user "$hb" config set model.provider gemini \
        && as_user "$hb" config set model.base_url "$u" \
        && as_user "$hb" config set model.default "$m" \
        || { err "hermes config set 失败；可手动编辑 $(home_dir)/.hermes/config.yaml 的 model: 段"; return 1; }
    info "已写入 config.yaml：provider=gemini, base_url=$u, model=$m"
    if confirm "是否同时写入 model_aliases（方便后续与自定义端点在 Telegram 中共存切换）？"; then
        local al
        al="$(ask "别名名称" "gemini-flash")"
        valid_alias "$al" && alias_yaml_upsert "$al" "$m" "gemini" "$u" "GEMINI_API_KEY"             && info "已同步添加别名 [$al]（Telegram 发 /model $al 即可切回）"
    fi
    info "验证：sudo -u $HERMES_USER -H env HERMES_HOME=$(home_dir)/.hermes $hb chat -q 'ping'"
}

# 自定义 OpenAI 兼容端点：provider / base_url / 模型名 必须写进 config.yaml
# （只写 .env 里的 OPENAI_BASE_URL 不会让 Hermes 切到 custom provider，也没有模型名）
# Key 放 .env 的 OPENAI_API_KEY
configure_custom() {
    local u m k hb
    hb="$(hermes_bin)" || { err "找不到 hermes，请先安装"; return 1; }
    u="$(ask "Base URL（通常以 /v1 结尾，如 https://api.example.com/v1）")"
    m="$(ask "模型名称（服务商提供的 model id）")"
    read -rsp "API Key（不回显）: " k; echo
    if [[ ! "$u" =~ ^https?://[^[:space:]]+$ ]]; then err "Base URL 必须以 http:// 或 https:// 开头"; return 1; fi
    if [[ -z "$m" || -z "$k" ]]; then err "模型名称和 API Key 都不能为空"; return 1; fi
    set_env OPENAI_API_KEY "$k" || return 1
    unset_env OPENAI_BASE_URL   # 清掉旧版脚本写的无效项，避免与 config.yaml 混淆
    as_user "$hb" config set model.provider custom \
        && as_user "$hb" config set model.base_url "$u" \
        && as_user "$hb" config set model.default "$m" \
        || { err "hermes config set 失败；可手动编辑 $(home_dir)/.hermes/config.yaml 的 model: 段"; return 1; }
    info "已写入 config.yaml：provider=custom, base_url=$u, model=$m"
    if confirm "是否同时写入 model_aliases（方便与 Gemini 在 Telegram 中共存切换）？"; then
        local al
        al="$(ask "别名名称" "proxy-model")"
        valid_alias "$al" && alias_yaml_upsert "$al" "$m" "custom" "$u" "OPENAI_API_KEY"             && info "已同步添加别名 [$al]（Telegram 发 /model $al 即可切换）"
    fi
    info "验证：sudo -u $HERMES_USER -H env HERMES_HOME=$(home_dir)/.hermes $hb chat -q 'ping'"
}

# 清理/删除指定模型配置或环境变量 Key
remove_custom_config() {
    local h cfg
    h="$(home_dir)" || { err "用户 $HERMES_USER 不存在"; return 1; }
    cfg="$h/.hermes/config.yaml"
    echo -e "${C}—— 删除模型/接口配置 ——${N}"
    echo "1) 删除自定义 OpenAI 兼容端点（清空 OPENAI_API_KEY / OPENAI_BASE_URL）"
    echo "2) 删除 Google Gemini 配置（清空 GEMINI_API_KEY）"
    echo "3) 删除指定模型别名（model_aliases 条目）"
    echo "4) 重置 config.yaml 中的 model: 配置段"
    echo "5) 删除指定 .env 环境变量"
    echo "0) 取消"
    case "$(ask "选择" 0)" in
        1)
            unset_env OPENAI_API_KEY
            unset_env OPENAI_BASE_URL
            info "已从 .env 移除 OPENAI_API_KEY 与 OPENAI_BASE_URL"
            if [[ -f "$cfg" ]] && grep -qE '^[[:space:]]*provider:[[:space:]]*custom' "$cfg"; then
                if confirm "检测到当前主模型为 custom，是否同时清空 config.yaml 的 model: 段？"; then
                    awk '/^model:/{skip=1; next} skip && /^[[:space:]]/{next} {skip=0; print}' "$cfg" > "$cfg.tmp" \
                        && chown "$HERMES_USER:$HERMES_USER" "$cfg.tmp" && mv -f "$cfg.tmp" "$cfg" \
                        && info "已移除 config.yaml 的 model: 段"
                fi
            fi
            ;;
        2)
            unset_env GEMINI_API_KEY
            info "已从 .env 移除 GEMINI_API_KEY"
            if [[ -f "$cfg" ]] && grep -qE '^[[:space:]]*provider:[[:space:]]*gemini' "$cfg"; then
                if confirm "检测到当前主模型为 gemini，是否同时清空 config.yaml 的 model: 段？"; then
                    awk '/^model:/{skip=1; next} skip && /^[[:space:]]/{next} {skip=0; print}' "$cfg" > "$cfg.tmp" \
                        && chown "$HERMES_USER:$HERMES_USER" "$cfg.tmp" && mv -f "$cfg.tmp" "$cfg" \
                        && info "已移除 config.yaml 的 model: 段"
                fi
            fi
            ;;
        3) delete_alias ;;
        4)
            if [[ -f "$cfg" ]]; then
                awk '/^model:/{skip=1; next} skip && /^[[:space:]]/{next} {skip=0; print}' "$cfg" > "$cfg.tmp" \
                    && chown "$HERMES_USER:$HERMES_USER" "$cfg.tmp" && mv -f "$cfg.tmp" "$cfg" \
                    && info "已清空 config.yaml 的 model: 段"
            else
                warn "未找到 $cfg"
            fi
            ;;
        5)
            local key
            key="$(ask "要删除的变量名（如 OPENAI_API_KEY / GEMINI_API_KEY）")"
            if valid_env_k "$key"; then
                unset_env "$key" && info "已移除 $key"
            else
                err "变量名格式无效"; return 1
            fi
            ;;
        *) return 1 ;;
    esac
}

configure() {
    user_exists || { err "用户 $HERMES_USER 不存在，请先部署"; return 1; }
    echo -e "${C}—— Telegram ——${N}"
    echo "Bot Token：在 Telegram 找 @BotFather 发 /newbot 获得"
    echo "User ID  ：给 @userinfobot 发消息获得（纯数字，多个用逗号分隔）"
    local token ids
    while true; do
        read -rsp "Bot Token（输入不回显，留空保持现有）: " token; echo
        if [[ -z "$token" ]]; then
            token="$(get_env TELEGRAM_BOT_TOKEN)"
            [[ -n "$token" ]] && break
            continue
        fi
        valid_token "$token" || { err "Token 格式不对"; continue; }
        if check_token "$token"; then
            info "Token 验证通过"
        else
            warn "Token 验证失败（可能是网络访问不了 Telegram API，或 Token 错误）"
            confirm "仍然使用？" || continue
        fi
        break
    done
    while true; do
        ids="$(ask "允许使用的 Telegram User ID" "$(get_env TELEGRAM_ALLOWED_USERS)")"
        valid_ids "$ids" && break
        err "必须是纯数字，多个用逗号分隔，例如 123456789,987654321"
    done
    set_env TELEGRAM_BOT_TOKEN "$token"   || return 1
    set_env TELEGRAM_ALLOWED_USERS "$ids" || return 1
    unset_env GATEWAY_ALLOW_ALL_USERS     # 安全：确保不开放给所有人
    info "Telegram 配置已写入 $(env_file)（权限 600）"

    echo -e "${C}—— 模型 ——${N}"
    echo "1) Google Gemini（原生 API，推荐）"
    echo "2) 自定义 OpenAI 兼容端点（base_url + 模型名 + key）"
    echo "3) 管理多模型别名（model_aliases，Gemini 与自定义端点共存）"
    echo "4) 删除已有模型/端点配置"
    echo "5) 稍后自己配（hermes model / hermes setup --portal）"
    case "$(ask "选择" 1)" in
        1) configure_gemini ;;
        2) configure_custom ;;
        3) manage_aliases ;;
        4) remove_custom_config ;;
        *) warn "请稍后以 $HERMES_USER 身份运行：sudo -u $HERMES_USER -H env HERMES_HOME=$(home_dir)/.hermes hermes model" ;;
    esac
}

# ---------- 4. systemd 服务 ----------
install_service() {
    local bin h; bin="$(hermes_bin)" || { err "找不到 hermes，请先安装"; return 1; }
    h="$(home_dir)" || return 1
    systemctl stop "$SERVICE" 2>/dev/null || true
    disable_user_gateway
    cat > "$UNIT" <<EOF
[Unit]
Description=Hermes Agent Gateway (Telegram)
After=network-online.target
Wants=network-online.target
# 不限制启动频率：开机时 DNS/网络未就绪导致连续失败，也不会停在 failed
StartLimitIntervalSec=0

[Service]
Type=simple
User=${HERMES_USER}
WorkingDirectory=${h}
Environment=HOME=${h}
Environment=HERMES_HOME=${h}/.hermes
Environment=PATH=${h}/.local/bin:${h}/.hermes/hermes-agent/venv/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=${bin} gateway run
Restart=always
RestartSec=10
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$UNIT"
    systemctl daemon-reload
    systemctl enable --now "$SERVICE"
    sleep 3
    if systemctl is-active --quiet "$SERVICE"; then
        info "服务已启动，去 Telegram 给你的 Bot 发条消息测试"
    else
        err "服务未能启动，查看日志：journalctl -u $SERVICE -n 50 --no-pager"
        return 1
    fi
}

# ---------- 其他操作 ----------
do_status() {
    systemctl status "$SERVICE" --no-pager -l 2>&1 | head -n 20
    echo
    echo "允许的用户：$(get_env TELEGRAM_ALLOWED_USERS)"
    echo "Token：$( [[ -n "$(get_env TELEGRAM_BOT_TOKEN)" ]] && echo 已配置 || echo 未配置 )"
    local h cfg; h="$(home_dir)" || return 0
    cfg="$h/.hermes/config.yaml"
    if [[ -f "$cfg" ]]; then
        echo "当前主模型配置："
        awk '/^model:/{flag=1; print; next} flag && /^[[:space:]]/{print; next} flag{exit}' "$cfg"
        if grep -q '^model_aliases:' "$cfg"; then
            echo "已配置的共存别名（model_aliases）："
            list_aliases
        fi
    fi
    if ls "$h"/.config/systemd/user/hermes-gateway*.service &>/dev/null; then
        warn "发现用户级 hermes-gateway 服务，可能与系统服务冲突（409）；重装服务可自动清理"
    fi
}

# Ctrl+C 只中断 journalctl，不会退出脚本
do_logs() {
    trap ':' INT
    journalctl -u "$SERVICE" -n 80 -f --no-pager
    trap - INT
    echo
}

do_restart() {
    unit_exists || { warn "systemd 服务尚未安装，请先执行 service"; return 1; }
    systemctl restart "$SERVICE" && info "已重启"
}

do_update() {
    user_exists || { err "用户 $HERMES_USER 不存在"; return 1; }
    local hb; hb="$(hermes_bin)" || { err "找不到 hermes，请先安装"; return 1; }
    info "更新 Hermes（$hb update）"
    as_user "$hb" update || { err "更新失败，可改用 install_hermes 重装"; return 1; }
    local was_active=0
    systemctl is-active --quiet "$SERVICE" 2>/dev/null && was_active=1
    [[ $was_active -eq 1 ]] && systemctl stop "$SERVICE"
    disable_user_gateway
    unit_exists && systemctl start "$SERVICE" && info "服务已启动"
}

do_backup() {
    local h dest was_active=0
    h="$(home_dir)" || { err "用户 $HERMES_USER 不存在"; return 1; }
    [[ -d "$h/.hermes" ]] || { err "找不到 $h/.hermes，没有可备份的数据"; return 1; }
    dest="/root/hermes-backup-$(date +%Y%m%d-%H%M%S).tar.gz"
    # 先停服务，避免 SQLite 等数据备出不一致的快照
    systemctl is-active --quiet "$SERVICE" 2>/dev/null && was_active=1
    [[ $was_active -eq 1 ]] && systemctl stop "$SERVICE"
    ( umask 077; tar -czf "$dest" -C "$h" .hermes ); local rc=$?
    [[ $was_active -eq 1 ]] && systemctl start "$SERVICE"
    [[ $rc -eq 0 ]] || { err "备份失败"; return 1; }
    info "已备份到 $dest（含 Token / API Key，权限 600，请妥善保管）"
}

do_clean() {
    local h; h="$(home_dir 2>/dev/null)" || h=""
    echo -e "${C}—— 当前占用 ——${N}"
    [[ -n "$h" ]] && du -sh "$h/.hermes" "$h/.cache" 2>/dev/null
    journalctl --disk-usage 2>/dev/null
    echo
    echo "将执行（不会动配置、.env 和记忆数据）："
    echo "  - 删除 /tmp 下残留的安装脚本"
    echo "  - 清理 $HERMES_USER 的 pip/uv 下载缓存（~/.cache/pip、~/.cache/uv，若存在）"
    echo "  - （可选，下一步单独确认）清理系统 journal"
    confirm "继续？" || return 0
    rm -f /tmp/hermes-install.*
    if [[ -n "$h" && -d "$h/.cache" ]]; then
        rm -rf "$h/.cache/pip" "$h/.cache/uv" 2>/dev/null
        info "已清理 ~/.cache 下的 pip/uv 缓存"
    fi
    warn "journalctl --vacuum 作用于【整台机器】所有服务的日志，无法只清 ${SERVICE}"
    if confirm "仍要清理全系统超过 7 天的 journal 日志？"; then
        journalctl --vacuum-time=7d >/dev/null 2>&1 && info "系统日志已清理"
    fi
    info "清理完成"
}

do_uninstall() {
    warn "将停止并删除 systemd 服务（默认保留用户和 ~/.hermes 数据）"
    confirm "继续？" || return 0
    if user_exists && confirm "卸载前先备份 ~/.hermes？"; then
        do_backup || confirm "备份失败，仍然继续？" || return 1
    fi
    systemctl disable --now "$SERVICE" 2>/dev/null
    rm -f "$UNIT"
    systemctl daemon-reload
    user_exists && disable_user_gateway
    info "服务已移除"
    if user_exists; then
        if confirm "同时删除用户 $HERMES_USER 及其全部数据（含记忆、配置、Hermes 程序）？"; then
            pkill -u "$HERMES_USER" 2>/dev/null; sleep 1
            pkill -9 -u "$HERMES_USER" 2>/dev/null
            userdel -r "$HERMES_USER" && info "用户已删除"
        fi
    fi
}

deploy() {
    ensure_user      || return 1
    install_hermes   || return 1
    configure        || return 1
    install_service
}

menu() {
    while true; do
        clear
        echo -e "${C}===== Hermes + Telegram 管理 =====${N}"
        echo " 1) 一键部署（用户+安装+配置+服务）"
        echo " 2) 修改 Telegram / 模型配置"
        echo " 3) 管理多模型别名（Gemini / 自定义端点共存）"
        echo " 4) 安装/重装 systemd 服务"
        echo " 5) 查看状态"
        echo " 6) 查看日志（Ctrl+C 返回菜单）"
        echo " 7) 重启服务"
        echo " 8) 更新 Hermes"
        echo " 9) 备份 ~/.hermes"
        echo "10) 清理日志/缓存"
        echo "11) 卸载"
        echo " 0) 退出"
        case "$(ask "选择")" in
            1) deploy; pause ;;
            2) configure && { unit_exists && do_restart; }; pause ;;
            3) manage_aliases; pause ;;
            4) install_service; pause ;;
            5) do_status; pause ;;
            6) do_logs ;;
            7) do_restart; pause ;;
            8) do_update; pause ;;
            9) do_backup; pause ;;
            10) do_clean; pause ;;
            11) do_uninstall; pause ;;
            0) exit 0 ;;
        esac
    done
}

need_root
case "${1:-menu}" in
    deploy)    deploy ;;
    config)    configure && { unit_exists && do_restart; } ;;
    aliases)   manage_aliases ;;
    service)   install_service ;;
    status)    do_status ;;
    logs)      do_logs ;;
    restart)   do_restart ;;
    update)    do_update ;;
    backup)    do_backup ;;
    clean)     do_clean ;;
    uninstall) do_uninstall ;;
    menu)      menu ;;
    *) echo "用法: $0 [deploy|config|aliases|service|status|logs|restart|update|backup|clean|uninstall]"; exit 1 ;;
esac
