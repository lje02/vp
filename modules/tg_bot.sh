#!/bin/bash

# ============================================
# Sing-box Telegram Bot Pro v2.2
#   - 完整模式：sing-box 管理机器人
#   - 探针模式：多机部署，仅发送通知（bash tg_bot.sh probe 可直接安装）
# ============================================

BOT_DIR="/etc/sing-box"
BOT_SCRIPT="$BOT_DIR/tg_worker.sh"
BOT_CONF="$BOT_DIR/tg_bot.conf"
BOT_SERVICE="/etc/systemd/system/tg-bot.service"
SING_BOX_CONFIG="$BOT_DIR/config.json"
STATE_DIR="$BOT_DIR/tg_state"
OFFSET_FILE="$BOT_DIR/tg_bot_offset"
PROBE_DIR="/etc/tg-probe"
PROBE_SCRIPT="$PROBE_DIR/tg_probe.sh"
PROBE_CONF="$PROBE_DIR/tg_probe.conf"
PROBE_SERVICE="/etc/systemd/system/tg-probe.service"
PROBE_AUTO=""
UPDATE_URL="https://raw.githubusercontent.com/lje02/vp/main/modules/tgbot.sh"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
BLUE='\033[0;34m'
PLAIN='\033[0m'

# ============================================
# 工具函数
# ============================================

view_logs() {
    echo -e "${YELLOW}正在查看机器人实时日志 (Ctrl+C 退出)...${PLAIN}"
    journalctl -u tg-bot -u tg-probe -f -n 50
}

# 校验新配置并原子替换；成功返回 0，失败返回 1（原配置不动，临时文件被清理）
apply_config() {
    local tmp=$1
    if [[ -s "$tmp" ]] && sing-box check -c "$tmp" &>/dev/null; then
        cp -p "$SING_BOX_CONFIG" "${SING_BOX_CONFIG}.bak"
        chmod --reference="$SING_BOX_CONFIG" "$tmp"
        chown --reference="$SING_BOX_CONFIG" "$tmp"
        mv "$tmp" "$SING_BOX_CONFIG"
        return 0
    fi
    rm -f "$tmp"
    return 1
}

valid_port() {
    [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

# 只设置 external_controller，保留已有的 secret 等其他 clash_api 配置
inject_api_config() {
    local port=$1
    if ! valid_port "$port"; then
        echo -e "${RED}✘ 端口无效: $port${PLAIN}"
        return 1
    fi
    if [[ ! -f "$SING_BOX_CONFIG" ]]; then
        echo -e "${YELLOW}⚠ 未找到 $SING_BOX_CONFIG，跳过 API 配置${PLAIN}"
        return 1
    fi
    port=$((10#$port))
    local tmp
    tmp=$(mktemp "${SING_BOX_CONFIG}.XXXXXX")
    if jq --arg addr "127.0.0.1:$port" \
        '.experimental.clash_api.external_controller = $addr' \
        "$SING_BOX_CONFIG" > "$tmp" && apply_config "$tmp"; then
        systemctl restart sing-box
        echo -e "${GREEN}✔ Sing-box API 已开启 (端口: $port)${PLAIN}"
        return 0
    fi
    rm -f "$tmp"
    echo -e "${RED}✘ 配置校验失败，原配置未改动${PLAIN}"
    return 1
}

change_api_port() {
    if [[ ! -f "$BOT_CONF" ]]; then
        echo -e "${RED}✘ 机器人尚未安装${PLAIN}"
        return
    fi
    read -rp "新端口 (0=不使用 API，仅让机器人不再查询，不改 sing-box 配置): " p
    if [[ "$p" =~ ^0+$ ]]; then
        sed -i "s/^API_PORT=.*/API_PORT=0/" "$BOT_CONF"
        systemctl restart tg-bot
        echo -e "${GREEN}✔ 已设为不使用 API，机器人已重启${PLAIN}"
        return
    fi
    if inject_api_config "$p"; then
        sed -i "s/^API_PORT=.*/API_PORT=$((10#$p))/" "$BOT_CONF"
        systemctl restart tg-bot
        echo -e "${GREEN}✔ 机器人已同步新端口并重启${PLAIN}"
    fi
}

# 降低 sing-box 日志量 + 限制 journald 占用
tune_logs() {
    read -rp "sing-box 日志级别 (warn/error/info，默认 warn): " lvl
    lvl=${lvl:-warn}
    case "$lvl" in
        warn|error|info) ;;
        *) echo -e "${RED}✘ 无效级别${PLAIN}"; return ;;
    esac
    if [[ -f "$SING_BOX_CONFIG" ]]; then
        local tmp
        tmp=$(mktemp "${SING_BOX_CONFIG}.XXXXXX")
        if jq --arg l "$lvl" '.log = ((.log // {}) + {"level": $l})' \
            "$SING_BOX_CONFIG" > "$tmp" && apply_config "$tmp"; then
            systemctl restart sing-box
            echo -e "${GREEN}✔ sing-box 日志级别已设为 $lvl${PLAIN}"
        else
            rm -f "$tmp"
            echo -e "${RED}✘ 配置校验失败，原配置未改动${PLAIN}"
        fi
    fi
    mkdir -p /etc/systemd/journald.conf.d
    cat > /etc/systemd/journald.conf.d/99-limit.conf <<EOF
[Journal]
SystemMaxUse=200M
MaxRetentionSec=2week
EOF
    systemctl restart systemd-journald
    echo -e "${GREEN}✔ journald 已限制为最多 200M / 保留 2 周${PLAIN}"
}

# ============================================
# 安装
# ============================================

install_bot() {
    echo -e "${YELLOW}--- Telegram 机器人安装 v2.1 ---${PLAIN}"

    apt update && apt install -y jq curl procps iproute2 openssl uuid-runtime 2>/dev/null
    mkdir -p "$BOT_DIR"

    read -rp "请输入 Bot Token: " TG_TOKEN
    read -rp "请输入管理员 Chat ID (多个用逗号分隔): " TG_CHATID
    TG_CHATID=${TG_CHATID// /}

    if [[ -z "$TG_TOKEN" || -z "$TG_CHATID" ]]; then
        echo -e "${RED}✘ Token 或 Chat ID 不能为空${PLAIN}"
        return
    fi
    if [[ ! "$TG_TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then
        echo -e "${RED}✘ Token 格式不正确${PLAIN}"
        return
    fi
    if [[ ! "$TG_CHATID" =~ ^-?[0-9]+(,-?[0-9]+)*$ ]]; then
        echo -e "${RED}✘ Chat ID 格式不正确（应为数字，多个用逗号分隔）${PLAIN}"
        return
    fi
    # Token 走 curl 配置文件描述符，避免出现在进程参数里
    if ! curl -s --max-time 10 -K <(printf 'url = "https://api.telegram.org/bot%s/getMe"\n' "$TG_TOKEN") \
        | jq -e '.ok == true' >/dev/null 2>&1; then
        echo -e "${RED}✘ Token 验证失败（无效，或服务器无法连接 Telegram）${PLAIN}"
        return
    fi

    read -rp "Sing-box API 端口 (直接回车=0，不启用；连接数改用 ss 统计): " API_PORT
    API_PORT=${API_PORT:-0}
    if [[ "$API_PORT" =~ ^0+$ ]]; then
        API_PORT=0
        echo -e "${CYAN}ℹ 不启用 Sing-box API，不会修改 sing-box 配置${PLAIN}"
    else
        if ! valid_port "$API_PORT"; then
            echo -e "${RED}✘ 端口无效${PLAIN}"
            return
        fi
        API_PORT=$((10#$API_PORT))
        # 注入失败则视为不启用，避免机器人去请求一个不存在的端口
        inject_api_config "$API_PORT" || API_PORT=0
    fi

    read -rp "定时状态推送间隔(分钟，0=关闭，默认60): " PUSH_INTERVAL
    PUSH_INTERVAL=${PUSH_INTERVAL:-60}
    if [[ ! "$PUSH_INTERVAL" =~ ^[0-9]+$ ]]; then
        echo -e "${YELLOW}⚠ 间隔无效，使用默认 60${PLAIN}"
        PUSH_INTERVAL=60
    fi

    (
        umask 077
        {
            printf 'TOKEN=%q\n' "$TG_TOKEN"
            printf 'ADMIN_IDS=%q\n' "$TG_CHATID"
            printf 'API_PORT=%q\n' "$API_PORT"
            printf 'PUSH_INTERVAL=%q\n' "$PUSH_INTERVAL"
        } > "$BOT_CONF"
    )
    chmod 600 "$BOT_CONF"

    # ============================================================
    # 生成后台工作脚本
    # ============================================================
    cat > "$BOT_SCRIPT" <<'WORKER_EOF'
#!/bin/bash

source /etc/sing-box/tg_bot.conf
ADMIN_IDS=${ADMIN_IDS// /}

LINK_DIR="/etc/sing-box/links"
SB_CONFIG="/etc/sing-box/config.json"
OFFSET_FILE="/etc/sing-box/tg_bot_offset"
STATE_DIR="/etc/sing-box/tg_state"

SB_DOWN=0            # 已发送过宕机告警
MANUAL_STOP=0        # 通过机器人手动停止（不告警）
LAST_DOWN_ALERT=0
LAST_RES_ALERT=0
LAST_CHECK=0
LAST_IP_TRY=0
LAST_PUSH_TIME=$(date +%s)   # 启动时不立即重复推送
declare -A UNAUTH_LOG

mkdir -p "$STATE_DIR" "$LINK_DIR"

# 只记录异常/状态变化，正常运行不输出，避免刷日志
log() { echo "[tg-bot] $*"; }

get_public_ip() {
    local u ip
    for u in https://api.ipify.org https://icanhazip.com https://ifconfig.me; do
        ip=$(curl -s4 --max-time 5 "$u" 2>/dev/null | tr -d '[:space:]')
        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            echo "$ip"
            return 0
        fi
    done
    return 1
}

SERVER_IP=$(get_public_ip || echo "未知")
CPU_CORES=$(nproc)

# ──────────────────────────────────────────
# 配置文件安全替换
# ──────────────────────────────────────────

apply_config() {
    local tmp=$1
    if [[ -s "$tmp" ]] && sing-box check -c "$tmp" &>/dev/null; then
        cp -p "$SB_CONFIG" "${SB_CONFIG}.bak"
        chmod --reference="$SB_CONFIG" "$tmp"
        chown --reference="$SB_CONFIG" "$tmp"
        mv "$tmp" "$SB_CONFIG"
        return 0
    fi
    rm -f "$tmp"
    return 1
}

rollback_config() {
    [[ -f "${SB_CONFIG}.bak" ]] && cp -p "${SB_CONFIG}.bak" "$SB_CONFIG"
    systemctl restart sing-box
}

# ──────────────────────────────────────────
# 会话状态管理（多步交互，如添加节点）
# ──────────────────────────────────────────

get_state() {
    cat "$STATE_DIR/${1}.json" 2>/dev/null
}

set_state() {
    local chat_id=$1 json=$2
    jq -c --argjson ts "$(date +%s)" '. + {ts: $ts}' <<<"$json" > "$STATE_DIR/${chat_id}.json"
}

clear_state() {
    rm -f "$STATE_DIR/${1}.json"
}

# 状态超过 5 分钟未完成视为过期
state_expired() {
    local ts now
    ts=$(jq -r '.ts // 0' "$STATE_DIR/${1}.json" 2>/dev/null)
    now=$(date +%s)
    (( now - ${ts:-0} > 300 ))
}

# ──────────────────────────────────────────
# 权限校验：支持多管理员（逗号分隔）
# ──────────────────────────────────────────
is_admin() {
    local uid=$1
    [[ -n "$uid" && ",$ADMIN_IDS," == *",$uid,"* ]]
}

first_admin() {
    echo "${ADMIN_IDS%%,*}"
}

# ──────────────────────────────────────────
# Telegram API 封装（Token 不出现在进程参数中）
# ──────────────────────────────────────────

# $1 = 方法名(可带查询串)，其余参数透传给 curl
tg_curl() {
    local path=$1
    shift
    curl -s "$@" -K <(printf 'url = "https://api.telegram.org/bot%s/%s"\n' "$TOKEN" "$path")
}

# 调用 API；失败时写一行日志；Markdown 解析失败自动降级为纯文本重发
tg_api() {
    local method=$1 body=$2 resp desc
    resp=$(tg_curl "$method" --max-time 15 -H "Content-Type: application/json" \
        --data-binary @- <<<"$body" 2>/dev/null)
    jq -e '.ok == true' >/dev/null 2>&1 <<<"$resp" && return 0

    desc=$(jq -r '.description // empty' <<<"$resp" 2>/dev/null)
    desc=${desc:-无响应(网络错误?)}

    if [[ "$desc" == *"parse entities"* ]] && jq -e 'has("parse_mode")' >/dev/null 2>&1 <<<"$body"; then
        body=$(jq -c 'del(.parse_mode)' <<<"$body")
        resp=$(tg_curl "$method" --max-time 15 -H "Content-Type: application/json" \
            --data-binary @- <<<"$body" 2>/dev/null)
        jq -e '.ok == true' >/dev/null 2>&1 <<<"$resp" && return 0
        desc=$(jq -r '.description // empty' <<<"$resp" 2>/dev/null)
        desc=${desc:-无响应(网络错误?)}
    fi

    case "$desc" in
        *"not modified"*|*"query is too old"*) ;;
        *) log "WARN: $method 失败: $desc" ;;
    esac
    return 1
}

send_msg() {
    local body
    body=$(jq -nc --arg c "$1" --arg t "$2" \
        '{chat_id:$c, text:$t, parse_mode:"Markdown", disable_web_page_preview:true}')
    tg_api sendMessage "$body"
}

send_keyboard() {
    local chat_id=$1 text=$2 kb=${3:-} body
    if [[ -z "$kb" ]]; then
        kb=null
    elif ! jq -e . >/dev/null 2>&1 <<<"$kb"; then
        log "WARN: 键盘 JSON 无效，已降级为无键盘消息"
        kb=null
    fi
    body=$(jq -nc --arg c "$chat_id" --arg t "$text" --argjson k "$kb" \
        '{chat_id:$c, text:$t, parse_mode:"Markdown", disable_web_page_preview:true}
         + (if $k then {reply_markup:$k} else {} end)')
    tg_api sendMessage "$body"
}

# 编辑已有消息（刷新用）
edit_msg() {
    local chat_id=$1 msg_id=$2 text=$3 kb=${4:-} body
    if [[ ! "$msg_id" =~ ^[0-9]+$ ]]; then
        send_keyboard "$chat_id" "$text" "$kb"
        return
    fi
    if [[ -z "$kb" ]]; then
        kb=null
    elif ! jq -e . >/dev/null 2>&1 <<<"$kb"; then
        log "WARN: 键盘 JSON 无效，已降级为无键盘消息"
        kb=null
    fi
    body=$(jq -nc --arg c "$chat_id" --argjson m "$msg_id" --arg t "$text" --argjson k "$kb" \
        '{chat_id:$c, message_id:$m, text:$t, parse_mode:"Markdown", disable_web_page_preview:true}
         + (if $k then {reply_markup:$k} else {} end)')
    tg_api editMessageText "$body"
}

answer_cb() {
    local body
    body=$(jq -nc --arg id "$1" --arg t "${2:-}" '{callback_query_id:$id, text:$t}')
    tg_api answerCallbackQuery "$body"
}

# 通知所有管理员
notify_admins() {
    local id
    for id in ${ADMIN_IDS//,/ }; do
        send_keyboard "$id" "$1" "${2:-}"
    done
}

register_commands() {
    tg_api setMyCommands '{
        "commands": [
            {"command":"start",   "description":"🏠 主菜单"},
            {"command":"status",  "description":"📊 完整状态报告"},
            {"command":"singbox", "description":"⚙️ 服务管理"},
            {"command":"nodes",   "description":"🔗 节点列表"},
            {"command":"links",   "description":"📂 分享链接"},
            {"command":"system",  "description":"🖥 系统监控"},
            {"command":"myid",    "description":"👤 我的信息"}
        ]
    }'
}

# ──────────────────────────────────────────
# CPU 使用率（含 irq/softirq/steal，iowait 计入空闲）
# ──────────────────────────────────────────
get_cpu_usage() {
    local u1 n1 s1 i1 w1 q1 sq1 st1 u2 n2 s2 i2 w2 q2 sq2 st2
    read -r _ u1 n1 s1 i1 w1 q1 sq1 st1 _ < /proc/stat
    sleep 0.2
    read -r _ u2 n2 s2 i2 w2 q2 sq2 st2 _ < /proc/stat

    local t1=$(( u1 + n1 + s1 + i1 + w1 + q1 + sq1 + st1 ))
    local t2=$(( u2 + n2 + s2 + i2 + w2 + q2 + sq2 + st2 ))
    local dt=$(( t2 - t1 ))
    local di=$(( (i2 + w2) - (i1 + w1) ))

    if (( dt > 0 )); then
        awk -v di="$di" -v dt="$dt" 'BEGIN{printf "%.1f", (1 - di/dt) * 100}'
    else
        echo "N/A"
    fi
}

# ──────────────────────────────────────────
# 数据采集函数
# ──────────────────────────────────────────

get_sb_status() {
    local pid active status_icon runtime cpu mem conns ports secret
    pid=$(systemctl show -p MainPID --value sing-box 2>/dev/null)
    [[ "$pid" == "0" ]] && pid=""
    active=$(systemctl is-active sing-box 2>/dev/null)

    if [[ "$active" == "active" && -n "$pid" ]]; then
        status_icon="✅ 运行中"
        local secs
        secs=$(ps -o etimes= -p "$pid" 2>/dev/null | tr -d ' ')
        secs=${secs:-0}
        runtime=$(printf "%02d:%02d:%02d" $((secs/3600)) $(((secs%3600)/60)) $((secs%60)))
        cpu=$(ps -p "$pid" -o %cpu= 2>/dev/null | tr -d ' ')
        cpu=${cpu:-0}
        mem=$(ps -p "$pid" -o rss= 2>/dev/null | awk '{printf "%.1f MB", $1/1024}')
        mem=${mem:-0 MB}
    else
        status_icon="❌ 已停止"
        runtime="N/A"; cpu="0"; mem="0 MB"
    fi

    # 活跃连接：优先 Clash API（带 secret），降级到 ss
    conns=""
    if [[ "${API_PORT:-0}" != "0" ]]; then
        secret=$(jq -r '.experimental.clash_api.secret // empty' "$SB_CONFIG" 2>/dev/null)
        local auth=()
        [[ -n "$secret" ]] && auth=(-H "Authorization: Bearer $secret")
        conns=$(curl -s --max-time 2 "${auth[@]}" "http://127.0.0.1:${API_PORT}/connections" 2>/dev/null \
            | jq '.connections | length' 2>/dev/null)
    fi
    if [[ ! "$conns" =~ ^[0-9]+$ ]]; then
        conns=$(ss -tnp 2>/dev/null | grep -c sing-box)
        conns=${conns:-0}
    fi

    ports=$(ss -tlnp 2>/dev/null | grep sing-box | \
        awk '{print $4}' | awk -F: '{print $NF}' | sort -un | tr '\n' ' ')
    [[ -z "$ports" ]] && ports="无"

    cat <<EOF
⚙️ *Sing-box 服务状态*
━━━━━━━━━━━━━━━━━━━━━━
🟢 状态: $status_icon
🔹 PID: ${pid:-N/A}
🔹 运行: $runtime
🔹 CPU: ${cpu}%
🔹 内存: $mem
🔹 连接: $conns 条
🔹 端口: $ports
━━━━━━━━━━━━━━━━━━━━━━
🕒 $(date '+%Y-%m-%d %H:%M:%S')
EOF
}

get_system_stats() {
    local uptime_str
    uptime_str=$(uptime -p 2>/dev/null | sed 's/up //')
    uptime_str=${uptime_str:-N/A}

    local mem_used mem_total mem_pct
    read -r mem_used mem_total < <(free -m | awk '/^Mem:/{print $3, $2}')
    mem_pct=$(awk -v u="${mem_used:-0}" -v t="${mem_total:-0}" \
        'BEGIN{ if (t>0) printf "%.1f", u/t*100; else print "0" }')

    local disk_used disk_total disk_pct
    read -r disk_used disk_total disk_pct < <(df -h / | awk 'NR==2{print $3,$2,$5}')

    local load
    load=$(uptime | awk -F'load average:' '{print $2}' | xargs 2>/dev/null)
    load=${load:-N/A}

    local cpu_pct
    cpu_pct=$(get_cpu_usage)

    local dev rx tx
    dev=$(ip route 2>/dev/null | awk '/default/{print $5; exit}')
    if [[ -n "$dev" ]]; then
        rx=$(awk -v d="$dev" '$1==d":" {printf "%.2f GB", $2/1073741824}' /proc/net/dev 2>/dev/null)
        tx=$(awk -v d="$dev" '$1==d":" {printf "%.2f GB", $10/1073741824}' /proc/net/dev 2>/dev/null)
    fi
    rx=${rx:-N/A}; tx=${tx:-N/A}

    cat <<EOF
🖥 *系统监控*
━━━━━━━━━━━━━━━━━━━━━━
🔹 CPU: ${cpu_pct}%
🔹 内存: ${mem_used}/${mem_total} MB (${mem_pct}%)
🔹 磁盘: ${disk_used}/${disk_total} (${disk_pct})
🔹 负载: $load
🔹 流量: ⬇️ $rx | ⬆️ $tx
🔹 运行: $uptime_str
━━━━━━━━━━━━━━━━━━━━━━
🕒 $(date '+%Y-%m-%d %H:%M:%S')
EOF
}

get_full_report() {
    printf "🌐 *服务器*: \`%s\`\n\n%s\n\n%s" \
        "$SERVER_IP" "$(get_sb_status)" "$(get_system_stats)"
}

# 从 config.json 读取入站节点列表（一次 jq 完成）
get_nodes_text() {
    if [[ ! -f "$SB_CONFIG" ]]; then
        echo "❌ 配置文件不存在"
        return
    fi
    local rows
    rows=$(jq -r '.inbounds[]? | "`\(.tag // "无tag")`  [\(.type) : \(.listen_port // "-")]"' \
        "$SB_CONFIG" 2>/dev/null)
    if [[ -z "$rows" ]]; then
        echo "暂无入站节点"
        return
    fi
    local count
    count=$(wc -l <<<"$rows")
    local out="🔗 *当前入站节点 ($count 个)*"$'\n'"━━━━━━━━━━━━━━━━━━━━━━"$'\n'
    local i=0 line
    while IFS= read -r line; do
        i=$((i + 1))
        out+="$i. $line"$'\n'
    done <<<"$rows"
    out+="━━━━━━━━━━━━━━━━━━━━━━"
    printf '%s' "$out"
}

# 读取分享链接文件列表（callback_data 限制 64 字节，超长文件名跳过）
get_links_menu_kb() {
    mkdir -p "$LINK_DIR"
    local list
    list=$(find "$LINK_DIR" -maxdepth 1 -type f -printf '%f\n' 2>/dev/null | sort)
    if [[ -z "$list" ]]; then
        echo '{"inline_keyboard":[[{"text":"📂 暂无链接文件","callback_data":"noop"}],[{"text":"⬅️ 返回主菜单","callback_data":"menu_main"}]]}'
        return
    fi
    jq -Rnc '{inline_keyboard: (
        [inputs | select(utf8bytelength <= 50)
         | [{text: ("🔗 " + .), callback_data: ("getlink_" + .)}]]
        + [[{text:"⬅️ 返回主菜单", callback_data:"menu_main"}]]
    )}' <<<"$list"
}

# 节点列表按钮：每个节点一个按钮 + 添加节点入口
get_nodes_kb() {
    local kb
    kb=$(jq -c '{inline_keyboard: (
        [.inbounds[]? | select(.tag != null and (.tag | utf8bytelength) <= 45)
         | [{text: ("🔹 \(.tag) [\(.type)]"), callback_data: ("node_detail_" + .tag)}]]
        + [[{text:"➕ 添加节点", callback_data:"node_add_menu"}],
           [{text:"⬅️ 返回主菜单", callback_data:"menu_main"}]]
    )}' "$SB_CONFIG" 2>/dev/null)
    if [[ -z "$kb" ]]; then
        kb='{"inline_keyboard":[[{"text":"➕ 添加节点","callback_data":"node_add_menu"}],[{"text":"⬅️ 返回主菜单","callback_data":"menu_main"}]]}'
    fi
    echo "$kb"
}

# ──────────────────────────────────────────
# 添加节点：VLESS+Reality
# ──────────────────────────────────────────

finalize_add_reality() {
    local chat_id=$1 port=$2 sni=$3
    local ip uuid tag keys private public sid tmp_json

    ip=$(get_public_ip) || ip=""
    if [[ -z "$ip" ]]; then
        send_msg "$chat_id" "❌ 无法获取服务器公网 IPv4，节点未添加"
        return
    fi
    uuid=$(uuidgen 2>/dev/null || cat /proc/sys/kernel/random/uuid)
    tag="reality-${port}"

    # tag 唯一性兜底
    if jq -e --arg t "$tag" '.inbounds[]? | select(.tag==$t)' "$SB_CONFIG" >/dev/null 2>&1; then
        tag="reality-${port}-$(date +%s | tail -c4)"
    fi

    keys=$(sing-box generate reality-keypair 2>/dev/null)
    private=$(echo "$keys" | awk -F': ' '/Private/{print $2}' | tr -d '[:space:]')
    public=$(echo "$keys"  | awk -F': ' '/Public/{print $2}'  | tr -d '[:space:]')
    sid=$(openssl rand -hex 8 2>/dev/null || head -c 8 /dev/urandom | od -An -tx1 | tr -d ' \n')

    if [[ -z "$private" || -z "$public" || -z "$sid" ]]; then
        send_msg "$chat_id" "❌ Reality 密钥对生成失败，节点未添加"
        return
    fi

    tmp_json=$(mktemp "${SB_CONFIG}.XXXXXX")
    jq --arg port "$port" --arg uuid "$uuid" --arg sni "$sni" \
       --arg priv "$private" --arg sid "$sid" --arg tag "$tag" \
       '.inbounds += [{"type":"vless","tag":$tag,"listen":"::","listen_port":($port|tonumber),
         "users":[{"uuid":$uuid,"flow":"xtls-rprx-vision"}],
         "tls":{"enabled":true,"server_name":$sni,
           "reality":{"enabled":true,"handshake":{"server":$sni,"server_port":443},
             "private_key":$priv,"short_id":[$sid]}}}]' \
       "$SB_CONFIG" > "$tmp_json"

    if ! apply_config "$tmp_json"; then
        send_msg "$chat_id" "❌ 配置校验失败，节点未添加（原配置未改动）"
        return
    fi

    systemctl restart sing-box
    sleep 1
    if systemctl is-active --quiet sing-box; then
        local link="vless://$uuid@$ip:$port?security=reality&sni=$sni&fp=chrome&pbk=$public&sid=$sid&type=tcp&flow=xtls-rprx-vision#$tag"
        mkdir -p "$LINK_DIR"
        ( umask 077; echo "$link" > "$LINK_DIR/${tag}.link" )
        send_keyboard "$chat_id" "✅ *节点添加成功！*
━━━━━━━━━━━━━━━━━━━━━━
🏷 Tag: \`$tag\`
🔌 端口: $port
🌐 SNI: $sni

\`$link\`" "$KB_BACK_MAIN"
    else
        rollback_config
        send_msg "$chat_id" "⚠️ sing-box 使用新配置启动失败，已自动回滚到原配置并重启"
    fi
}

# 多步会话状态机
handle_conversation() {
    local chat_id=$1 text=$2
    local state
    state=$(get_state "$chat_id")
    [[ -z "$state" ]] && return

    if state_expired "$chat_id"; then
        clear_state "$chat_id"
        send_msg "$chat_id" "⌛ 操作已超时（超过5分钟未完成），请重新发起"
        return
    fi

    local action step
    action=$(jq -r '.action' <<<"$state")
    step=$(jq -r '.step' <<<"$state")

    case "$action" in
        add_reality)
            case "$step" in
                1) # 端口
                    local port="$text"
                    [[ "$port" == "-" ]] && port="443"
                    if [[ ! "$port" =~ ^[0-9]{1,5}$ ]] || (( 10#$port < 1 || 10#$port > 65535 )); then
                        send_msg "$chat_id" "❌ 端口无效，请输入 1-65535 之间的数字，或发送 /cancel 取消"
                        return
                    fi
                    port=$((10#$port))
                    if ss -tulnp 2>/dev/null | grep -qP ":${port}(?:\s|$)"; then
                        send_msg "$chat_id" "❌ 端口 $port 已被占用，请换一个，或发送 /cancel 取消"
                        return
                    fi
                    set_state "$chat_id" "{\"action\":\"add_reality\",\"step\":2,\"port\":\"$port\"}"
                    send_msg "$chat_id" "✅ 端口: $port
请输入 Reality 目标 SNI 域名
发送 \`-\` 使用默认值 music.apple.com
发送 /cancel 取消"
                    ;;
                2) # SNI
                    local sni="$text"
                    [[ "$sni" == "-" ]] && sni="music.apple.com"
                    if [[ ! "$sni" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
                        send_msg "$chat_id" "❌ 域名格式无效，请重新输入，或发送 /cancel 取消"
                        return
                    fi
                    local port
                    port=$(jq -r '.port' <<<"$state")
                    clear_state "$chat_id"
                    send_msg "$chat_id" "⏳ 正在生成节点，请稍候..."
                    finalize_add_reality "$chat_id" "$port" "$sni"
                    ;;
            esac
            ;;
        *)
            clear_state "$chat_id"
            ;;
    esac
}

KB_MAIN='{
    "inline_keyboard":[
        [{"text":"📊 完整报告","callback_data":"full_report"},
         {"text":"⚙️ 服务管理","callback_data":"menu_singbox"}],
        [{"text":"🔗 节点列表","callback_data":"menu_nodes"},
         {"text":"📂 分享链接","callback_data":"menu_links"}],
        [{"text":"🖥 系统监控","callback_data":"menu_system"},
         {"text":"🔄 刷新","callback_data":"full_report"}]
    ]
}'

KB_SINGBOX='{
    "inline_keyboard":[
        [{"text":"▶️ 启动","callback_data":"sb_start"},
         {"text":"🛑 停止","callback_data":"sb_stop"},
         {"text":"🔄 重启","callback_data":"sb_restart"}],
        [{"text":"📋 查看日志(50行)","callback_data":"sb_logs"}],
        [{"text":"⬅️ 返回主菜单","callback_data":"menu_main"}]
    ]
}'

KB_BACK_MAIN='{"inline_keyboard":[[{"text":"⬅️ 返回主菜单","callback_data":"menu_main"}]]}'
KB_REFRESH_MAIN='{"inline_keyboard":[[{"text":"🔄 刷新","callback_data":"full_report"},{"text":"🏠 主菜单","callback_data":"menu_main"}]]}'

# ──────────────────────────────────────────
# 告警检测：状态变化时才通知，重复提醒有冷却
# ──────────────────────────────────────────

check_alerts() {
    local now
    now=$(date +%s)
    (( now - LAST_CHECK < 30 )) && return
    LAST_CHECK=$now

    # 公网 IP 未获取到时，每 5 分钟重试
    if [[ "$SERVER_IP" == "未知" ]] && (( now - LAST_IP_TRY > 300 )); then
        LAST_IP_TRY=$now
        SERVER_IP=$(get_public_ip || echo "未知")
    fi

    # 服务宕机 / 恢复（不再提前 return，避免跳过后面的资源告警）
    if ! systemctl is-active --quiet sing-box; then
        if (( MANUAL_STOP == 0 )) && { (( SB_DOWN == 0 )) || (( now - LAST_DOWN_ALERT >= 1800 )); }; then
            notify_admins "🚨 *服务宕机告警*
━━━━━━━━━━━━━━━━━━━━━━
📍 服务器: \`$SERVER_IP\`
❌ sing-box 已停止！
🕒 $(date '+%H:%M:%S')"
            SB_DOWN=1
            LAST_DOWN_ALERT=$now
        fi
    else
        MANUAL_STOP=0
        if (( SB_DOWN == 1 )); then
            SB_DOWN=0
            notify_admins "✅ *服务已恢复*
📍 服务器: \`$SERVER_IP\`
🕒 $(date '+%H:%M:%S')"
        fi
    fi

    # 高负载 / 内存告警（冷却 30 分钟）
    (( now - LAST_RES_ALERT < 1800 )) && return

    local load1 load_int limit_int mem_avail mem_total mem_pct
    load1=$(awk '{print $1}' /proc/loadavg 2>/dev/null)
    load1=${load1:-0}
    load_int=$(awk -v l="$load1" 'BEGIN{printf "%d", l * 100}')
    limit_int=$(( CPU_CORES * 100 ))

    read -r mem_avail mem_total < <(free | awk '/^Mem:/{print $7, $2}')
    mem_pct=0
    (( ${mem_total:-0} > 0 )) && mem_pct=$(( (mem_total - mem_avail) * 100 / mem_total ))

    if (( load_int > limit_int )) || (( mem_pct > 90 )); then
        notify_admins "⚠️ *资源告警*
━━━━━━━━━━━━━━━━━━━━━━
📍 服务器: \`$SERVER_IP\`
🔹 负载: $load1 (核心: $CPU_CORES)
🔹 内存: ${mem_pct}%
🕒 $(date '+%H:%M:%S')"
        LAST_RES_ALERT=$now
    fi
}

# 定时推送
check_scheduled_push() {
    [[ "${PUSH_INTERVAL:-0}" =~ ^[0-9]+$ ]] || return
    (( PUSH_INTERVAL == 0 )) && return
    local now interval
    now=$(date +%s)
    interval=$(( PUSH_INTERVAL * 60 ))
    if (( now - LAST_PUSH_TIME >= interval )); then
        send_keyboard "$(first_admin)" "$(get_full_report)" "$KB_REFRESH_MAIN"
        LAST_PUSH_TIME=$now
    fi
}

# ──────────────────────────────────────────
# 指令 & 回调处理
# ──────────────────────────────────────────

handle_command() {
    local chat_id=$1 cmd=$2

    case "$cmd" in
        /start|/help)
            local welcome="🤖 *Sing-box 管理机器人*
━━━━━━━━━━━━━━━━━━━━━━
📍 服务器: \`$SERVER_IP\`
请使用下方按钮或底部菜单操作
━━━━━━━━━━━━━━━━━━━━━━"
            send_keyboard "$chat_id" "$welcome" "$KB_MAIN"
            ;;
        /status)
            send_keyboard "$chat_id" "$(get_full_report)" "$KB_REFRESH_MAIN"
            ;;
        /singbox)
            send_keyboard "$chat_id" "$(get_sb_status)" "$KB_SINGBOX"
            ;;
        /nodes)
            send_keyboard "$chat_id" "$(get_nodes_text)" "$(get_nodes_kb)"
            ;;
        /links)
            local kb
            kb=$(get_links_menu_kb)
            send_keyboard "$chat_id" "📂 *节点分享链接库*
━━━━━━━━━━━━━━━━━━━━━━
路径: \`$LINK_DIR\`
请选择文件查看链接：" "$kb"
            ;;
        /system)
            send_keyboard "$chat_id" "$(get_system_stats)" "$KB_BACK_MAIN"
            ;;
        /myid)
            send_msg "$chat_id" "👤 *你的信息*
━━━━━━━━━━━━━━━━━━━━━━
🔹 Chat ID: \`$chat_id\`
🔹 服务器: \`$SERVER_IP\`
🔹 权限: 管理员"
            ;;
    esac
}

handle_callback() {
    local chat_id=$1 msg_id=$2 cb_id=$3 data=$4
    local toast="" new_text="" new_kb=""

    case "$data" in
        # ── 菜单导航 ──
        menu_main)
            new_text="🤖 *Sing-box 管理机器人*
━━━━━━━━━━━━━━━━━━━━━━
📍 服务器: \`$SERVER_IP\`
请选择操作："
            new_kb="$KB_MAIN"
            toast="主菜单"
            ;;
        menu_singbox)
            new_text="$(get_sb_status)"
            new_kb="$KB_SINGBOX"
            toast="服务管理"
            ;;
        menu_nodes)
            new_text="$(get_nodes_text)"
            new_kb="$(get_nodes_kb)"
            toast="节点列表"
            ;;
        menu_system)
            new_text="$(get_system_stats)"
            new_kb="$KB_BACK_MAIN"
            toast="系统监控"
            ;;
        menu_links)
            new_text="📂 *节点分享链接库*
━━━━━━━━━━━━━━━━━━━━━━
路径: \`$LINK_DIR\`
请选择文件："
            new_kb="$(get_links_menu_kb)"
            toast="链接库"
            ;;
        full_report)
            new_text="$(get_full_report)"
            new_kb="$KB_REFRESH_MAIN"
            toast="已刷新"
            ;;

        # ── 服务操作 ──
        sb_start)
            if systemctl start sing-box; then
                MANUAL_STOP=0
                toast="▶️ 已启动"
            else
                toast="❌ 启动失败"
            fi
            sleep 1
            new_text="$(get_sb_status)"
            new_kb="$KB_SINGBOX"
            ;;
        sb_stop)
            systemctl stop sing-box
            MANUAL_STOP=1          # 手动停止不触发宕机告警
            sleep 1
            new_text="$(get_sb_status)"
            new_kb="$KB_SINGBOX"
            toast="🛑 已停止"
            ;;
        sb_restart)
            if systemctl restart sing-box; then
                MANUAL_STOP=0
                toast="🔄 已重启"
            else
                toast="❌ 重启失败"
            fi
            sleep 2
            new_text="$(get_sb_status)"
            new_kb="$KB_SINGBOX"
            ;;
        sb_logs)
            # 日志不走 editMessage（太长），单独发一条
            answer_cb "$cb_id" "📋 获取日志中..."
            local log_text bt='```'
            log_text=$(journalctl -u sing-box -n 50 --no-pager -o short 2>/dev/null)
            [[ -z "$log_text" ]] && log_text="(journal 中没有 sing-box 日志；若配置了 log.output 文件，请直接查看该文件)"
            log_text=${log_text//"$bt"/"'''"}
            # 保留最新的内容（取末尾 3500 字符）
            (( ${#log_text} > 3500 )) && log_text=${log_text: -3500}
            send_keyboard "$chat_id" "\`\`\`
${log_text}
\`\`\`" "$KB_SINGBOX"
            return
            ;;

        # ── 节点管理 ──
        node_add_menu)
            new_text="➕ *添加节点*
━━━━━━━━━━━━━━━━━━━━━━
请选择协议类型："
            new_kb='{"inline_keyboard":[[{"text":"VLESS + Reality","callback_data":"node_add_reality"}],[{"text":"其他协议 (敬请期待)","callback_data":"noop"}],[{"text":"⬅️ 返回","callback_data":"menu_nodes"}]]}'
            toast="选择协议"
            ;;
        node_add_reality)
            set_state "$chat_id" '{"action":"add_reality","step":1}'
            new_text="➕ *添加 VLESS+Reality 节点 (1/2)*
━━━━━━━━━━━━━━━━━━━━━━
请直接回复监听端口号
发送 \`-\` 使用默认端口 443
发送 /cancel 取消"
            new_kb='{"inline_keyboard":[[{"text":"❌ 取消","callback_data":"cancel_conv"}]]}'
            toast="等待输入端口"
            ;;
        node_detail_*)
            local tag="${data#node_detail_}"
            if [[ "$tag" == */* ]]; then answer_cb "$cb_id" "无效节点"; return; fi
            local link_file="$LINK_DIR/${tag}.link"
            local link_text="(无保存链接)"
            [[ -f "$link_file" ]] && link_text=$(cat "$link_file")
            new_text="🔗 *节点详情*
━━━━━━━━━━━━━━━━━━━━━━
🏷 Tag: \`$tag\`

\`$link_text\`"
            new_kb="{\"inline_keyboard\":[[{\"text\":\"🗑 删除此节点\",\"callback_data\":\"node_del_confirm_$tag\"}],[{\"text\":\"⬅️ 返回节点列表\",\"callback_data\":\"menu_nodes\"}]]}"
            toast="节点详情"
            ;;
        node_del_confirm_*)
            local tag="${data#node_del_confirm_}"
            new_text="⚠️ 确定要删除节点 \`$tag\` 吗？此操作不可撤销，路由分流规则如果引用了该节点需要手动检查。"
            new_kb="{\"inline_keyboard\":[[{\"text\":\"✅ 确认删除\",\"callback_data\":\"node_del_do_$tag\"},{\"text\":\"❌ 取消\",\"callback_data\":\"node_detail_$tag\"}]]}"
            toast="请确认"
            ;;
        node_del_do_*)
            local tag="${data#node_del_do_}"
            if [[ "$tag" == */* ]]; then answer_cb "$cb_id" "无效节点"; return; fi
            answer_cb "$cb_id" "删除中..."
            local tmp_json
            tmp_json=$(mktemp "${SB_CONFIG}.XXXXXX")
            jq --arg t "$tag" '.inbounds |= map(select(.tag != $t))' "$SB_CONFIG" > "$tmp_json"
            if apply_config "$tmp_json"; then
                rm -f "$LINK_DIR/${tag}.link"
                if systemctl restart sing-box; then
                    edit_msg "$chat_id" "$msg_id" "✅ 节点 \`$tag\` 已删除" "$KB_BACK_MAIN"
                else
                    rollback_config
                    edit_msg "$chat_id" "$msg_id" "⚠️ 删除后 sing-box 重启失败，已回滚到原配置" "$KB_BACK_MAIN"
                fi
            else
                edit_msg "$chat_id" "$msg_id" "❌ 删除失败，配置校验未通过（原配置未改动）" "$KB_BACK_MAIN"
            fi
            return
            ;;

        # ── 分享链接 ──
        getlink_*)
            local fname="${data#getlink_}"
            answer_cb "$cb_id" "读取中..."
            if [[ "$fname" == */* || "$fname" == .* ]]; then
                send_msg "$chat_id" "❌ 无效的文件名"
                return
            fi
            local fpath="$LINK_DIR/$fname"
            if [[ -f "$fpath" ]]; then
                local link_content
                link_content=$(tr -d '\r' < "$fpath")
                local back_kb='{"inline_keyboard":[[{"text":"⬅️ 返回链接库","callback_data":"menu_links"},{"text":"🏠 主菜单","callback_data":"menu_main"}]]}'
                send_keyboard "$chat_id" "📋 \`$fname\`
━━━━━━━━━━━━━━━━━━━━━━
\`$link_content\`" "$back_kb"
            else
                send_msg "$chat_id" "❌ 文件不存在: \`$fname\`"
            fi
            return
            ;;

        noop)
            answer_cb "$cb_id" ""
            return
            ;;

        cancel_conv)
            clear_state "$chat_id"
            new_text="✅ 已取消"
            new_kb="$(get_nodes_kb)"
            toast="已取消"
            ;;
    esac

    answer_cb "$cb_id" "$toast"
    [[ -n "$new_text" ]] && edit_msg "$chat_id" "$msg_id" "$new_text" "$new_kb"
}

# ──────────────────────────────────────────
# 主循环
# ──────────────────────────────────────────

if [[ -z "$TOKEN" || -z "$ADMIN_IDS" ]]; then
    log "ERROR: tg_bot.conf 中缺少 TOKEN 或 ADMIN_IDS，退出"
    exit 1
fi

register_commands

notify_admins "✅ *机器人已启动*
━━━━━━━━━━━━━━━━━━━━━━
📍 服务器: \`$SERVER_IP\`
🕒 $(date '+%Y-%m-%d %H:%M:%S')" "$KB_MAIN"

OFFSET=$(cat "$OFFSET_FILE" 2>/dev/null)
[[ "$OFFSET" =~ ^[0-9]+$ ]] || OFFSET=0
FAIL_COUNT=0

while true; do
    check_alerts
    check_scheduled_push

    # 长轮询拉取更新（超时 20s），只接收需要的更新类型
    RESPONSE=$(tg_curl "getUpdates?offset=${OFFSET}&timeout=20&allowed_updates=%5B%22message%22%2C%22callback_query%22%5D" \
        --max-time 25 2>/dev/null)

    # 失败时指数退避，最长 60s；只在首次失败和恢复时记日志，避免刷屏
    if ! jq -e '.ok == true' >/dev/null 2>&1 <<<"$RESPONSE"; then
        FAIL_COUNT=$(( FAIL_COUNT + 1 ))
        if (( FAIL_COUNT == 1 )); then
            ERR_DESC=$(jq -r '.description // empty' <<<"$RESPONSE" 2>/dev/null)
            log "WARN: getUpdates 失败: ${ERR_DESC:-网络错误/无响应}（将指数退避重试）"
        fi
        BACKOFF=$(( FAIL_COUNT > 6 ? 60 : 2 ** FAIL_COUNT ))
        sleep "$BACKOFF"
        continue
    fi
    if (( FAIL_COUNT > 0 )); then
        log "INFO: 与 Telegram 的连接已恢复（此前连续失败 $FAIL_COUNT 次）"
        FAIL_COUNT=0
    fi

    while IFS= read -r update; do
        [[ -z "$update" ]] && continue

        UPDATE_ID=$(jq -r '.update_id' <<<"$update")
        OFFSET=$(( UPDATE_ID + 1 ))
        echo "$OFFSET" > "$OFFSET_FILE"

        local_chat=$(jq -r '.message.chat.id // .callback_query.message.chat.id // empty' <<<"$update")
        local_user=$(jq -r '.message.from.id // .callback_query.from.id // empty' <<<"$update")

        # 权限校验：未授权用户静默忽略（同一用户每小时最多记一条日志）
        if [[ -z "$local_chat" ]] || ! is_admin "$local_user"; then
            if [[ -n "$local_user" ]]; then
                NOW=$(date +%s)
                if (( NOW - ${UNAUTH_LOG[$local_user]:-0} > 3600 )); then
                    log "WARN: 忽略未授权用户 $local_user 的请求"
                    UNAUTH_LOG[$local_user]=$NOW
                fi
            fi
            continue
        fi

        MSG_TEXT=$(jq -r '.message.text // empty' <<<"$update")
        CB_DATA=$(jq -r '.callback_query.data // empty' <<<"$update")
        CB_ID=$(jq -r '.callback_query.id // empty' <<<"$update")
        MSG_ID=$(jq -r '.callback_query.message.message_id // empty' <<<"$update")

        if [[ -n "$MSG_TEXT" ]]; then
            # 只取第一个词作为命令（忽略 /cmd@botname 后缀）
            cmd=$(awk '{print $1}' <<<"$MSG_TEXT" | cut -d'@' -f1)

            if [[ "$cmd" == "/cancel" ]]; then
                clear_state "$local_chat"
                send_msg "$local_chat" "✅ 已取消当前操作"
            elif [[ -f "$STATE_DIR/${local_chat}.json" && "$MSG_TEXT" != /* ]]; then
                handle_conversation "$local_chat" "$MSG_TEXT"
            else
                handle_command "$local_chat" "$cmd"
            fi
        fi

        if [[ -n "$CB_DATA" ]]; then
            handle_callback "$local_chat" "$MSG_ID" "$CB_ID" "$CB_DATA"
        fi

    done < <(jq -c '.result[]' <<<"$RESPONSE" 2>/dev/null)

done
WORKER_EOF

    chmod 700 "$BOT_SCRIPT"

    cat > "$BOT_SERVICE" <<EOF
[Unit]
Description=Sing-box Telegram Bot v2.1
After=network-online.target sing-box.service
Wants=network-online.target
# 崩溃循环保护：60 秒内连续失败 5 次则停止重启，避免刷日志/刷 Telegram
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
ExecStart=/bin/bash $BOT_SCRIPT
Restart=always
RestartSec=5
StandardOutput=journal
StandardError=journal
SyslogIdentifier=tg-bot

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable tg-bot
    systemctl restart tg-bot   # 重装时必须 restart，否则旧 worker 仍在运行
    echo -e "${GREEN}✔ 机器人 v2.1 已启动！发送 /start 开始使用。${PLAIN}"
    echo -e "${CYAN}提示：可用菜单 6 降低 sing-box 日志量并限制 journald 占用。${PLAIN}"
}

# ============================================
# 其他管理函数
# ============================================

# ============================================
# 纯探针模式（多机部署：只发送通知，不拉取、不接收任何指令）
# ============================================

# 读取一项配置：环境变量已提供则直接使用；自动模式下取默认值；否则交互询问
ask() {
    local var=$1 prompt=$2 def=${3:-} v
    [[ -n "${!var}" ]] && return 0
    if [[ -n "$PROBE_AUTO" ]]; then
        printf -v "$var" '%s' "$def"
        return 0
    fi
    read -rp "$prompt" v
    printf -v "$var" '%s' "${v:-$def}"
}

install_probe() {
    echo -e "${YELLOW}--- 纯探针安装（仅发送通知，不接收指令）---${PLAIN}"
    echo -e "${CYAN}建议使用一个单独的『只发通知』Bot Token，不要用带管理权限的管理机器人 Token。${PLAIN}"

    # 支持环境变量批量部署：PROBE_TOKEN / PROBE_CHAT / PROBE_NAME / PROBE_PUSH /
    # PROBE_SERVICES / PROBE_PORTS / PROBE_HEARTBEAT（同时提供 TOKEN 和 CHAT 即为自动模式）
    local P_TOKEN=${PROBE_TOKEN:-} P_CHAT=${PROBE_CHAT:-} P_NAME=${PROBE_NAME:-}
    local P_PUSH=${PROBE_PUSH:-} P_SERVICES=${PROBE_SERVICES:-} P_PORTS=${PROBE_PORTS:-}
    local P_HB=${PROBE_HEARTBEAT:-}
    PROBE_AUTO=""
    [[ -n "$P_TOKEN" && -n "$P_CHAT" ]] && PROBE_AUTO=1

    apt update && apt install -y jq curl procps iproute2 2>/dev/null

    ask P_TOKEN "请输入 Bot Token: "
    ask P_CHAT  "请输入接收通知的 Chat ID (多个用逗号分隔): "
    P_CHAT=${P_CHAT// /}
    if [[ -z "$P_TOKEN" || -z "$P_CHAT" ]]; then
        echo -e "${RED}✘ Token 或 Chat ID 不能为空${PLAIN}"
        return 1
    fi
    if [[ ! "$P_TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]]; then
        echo -e "${RED}✘ Token 格式不正确${PLAIN}"
        return 1
    fi
    if [[ ! "$P_CHAT" =~ ^-?[0-9]+(,-?[0-9]+)*$ ]]; then
        echo -e "${RED}✘ Chat ID 格式不正确（应为数字，多个用逗号分隔）${PLAIN}"
        return 1
    fi
    if ! curl -s --max-time 10 -K <(printf 'url = "https://api.telegram.org/bot%s/getMe"\n' "$P_TOKEN") \
        | jq -e '.ok == true' >/dev/null 2>&1; then
        echo -e "${RED}✘ Token 验证失败（无效，或服务器无法连接 Telegram）${PLAIN}"
        return 1
    fi

    ask P_NAME "机器名称 (显示在每条消息里，默认 $(hostname)): " "$(hostname)"
    case "$P_NAME" in
        *'`'*|*'"'*|*'\'*|*'$'*)
            echo -e "${RED}✘ 机器名称不能包含 \` \" \\ \$ 字符${PLAIN}"
            return 1 ;;
    esac

    ask P_PUSH "定时状态报告间隔(分钟，0=只告警，默认 1440=每天一次): " 1440
    if [[ ! "$P_PUSH" =~ ^[0-9]+$ ]]; then
        echo -e "${YELLOW}⚠ 间隔无效，使用默认 1440${PLAIN}"
        P_PUSH=1440
    fi

    ask P_SERVICES "监控的 systemd 服务 (逗号分隔，如 nginx,sing-box，可留空): "
    P_SERVICES=${P_SERVICES// /}
    if [[ -n "$P_SERVICES" && ! "$P_SERVICES" =~ ^[A-Za-z0-9@._:-]+(,[A-Za-z0-9@._:-]+)*$ ]]; then
        echo -e "${RED}✘ 服务名格式不正确${PLAIN}"
        return 1
    fi
    ask P_PORTS "监控的本机监听端口 (逗号分隔，如 443,80，可留空): "
    P_PORTS=${P_PORTS// /}
    if [[ -n "$P_PORTS" && ! "$P_PORTS" =~ ^[0-9]+(,[0-9]+)*$ ]]; then
        echo -e "${RED}✘ 端口格式不正确${PLAIN}"
        return 1
    fi
    ask P_HB "心跳 URL (healthchecks.io 等，用于发现整机宕机，可留空): "
    local hb_re='^https?://[^[:space:]"\\]+$'
    if [[ -n "$P_HB" && ! "$P_HB" =~ $hb_re ]]; then
        echo -e "${RED}✘ 心跳 URL 格式不正确${PLAIN}"
        return 1
    fi

    mkdir -p "$PROBE_DIR"
    chmod 700 "$PROBE_DIR"
    (
        umask 077
        {
            printf 'TOKEN=%q\n' "$P_TOKEN"
            printf 'CHAT_IDS=%q\n' "$P_CHAT"
            printf 'NODE_NAME=%q\n' "$P_NAME"
            printf 'PUSH_INTERVAL=%q\n' "$P_PUSH"
            printf 'WATCH_SERVICES=%q\n' "$P_SERVICES"
            printf 'WATCH_PORTS=%q\n' "$P_PORTS"
            printf 'HEARTBEAT_URL=%q\n' "$P_HB"
            cat <<'EOF'

# ── 可调阈值（修改后执行 systemctl restart tg-probe 生效）──
LOAD_FACTOR=1.5        # 5 分钟负载 > 核心数 × 该值 时告警
MEM_LIMIT=90           # 内存占用百分比告警线
DISK_LIMIT=85          # 磁盘占用百分比告警线（所有挂载点）
CONFIRM_COUNT=3        # 连续异常多少次检查(每次约30秒)才告警，防抖
REMIND_INTERVAL=3600   # 持续异常时的重复提醒间隔(秒)
HB_INTERVAL=180        # 心跳间隔(秒)，healthchecks 的 Period 需与此一致
EOF
        } > "$PROBE_CONF"
    )
    chmod 600 "$PROBE_CONF"

    cat > "$PROBE_SCRIPT" <<'PROBE_EOF'
#!/bin/bash
# tg-probe：纯探针。只调用 sendMessage，不拉取更新、不接收指令，
# 因此不会与其他进程的 getUpdates 冲突，可在任意多台机器上使用同一个 Token。

source /etc/tg-probe/tg_probe.conf

: "${NODE_NAME:=$(hostname)}"
: "${PUSH_INTERVAL:=0}"
: "${LOAD_FACTOR:=1.5}"
: "${MEM_LIMIT:=90}"
: "${DISK_LIMIT:=85}"
: "${CONFIRM_COUNT:=3}"
: "${REMIND_INTERVAL:=3600}"
: "${HB_INTERVAL:=180}"
NODE_NAME=${NODE_NAME//\`/}
CHAT_IDS=${CHAT_IDS// /}
WATCH_SERVICES=${WATCH_SERVICES// /}
WATCH_PORTS=${WATCH_PORTS// /}

declare -A BAD_COUNT ALERTED LAST_ALERT
SEND_FAIL=0; LAST_TRY=0; LAST_ERR=""
HB_FAIL=0; LAST_HB=0; LAST_CHECK=0; LAST_IP_TRY=0

# 只记录异常/状态变化，正常运行不输出
log() { echo "[tg-probe] $*"; }

get_public_ip() {
    local u ip
    for u in https://api.ipify.org https://icanhazip.com https://ifconfig.me; do
        ip=$(curl -s4 --max-time 5 "$u" 2>/dev/null | tr -d '[:space:]')
        if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            echo "$ip"
            return 0
        fi
    done
    return 1
}

# ──────────────────────────────────────────
# Telegram 发送（Token 不出现在进程参数中；处理 429 限流与网络抖动）
# ──────────────────────────────────────────

tg_curl() {
    local path=$1
    shift
    curl -s "$@" -K <(printf 'url = "https://api.telegram.org/bot%s/%s"\n' "$TOKEN" "$path")
}

# 成功返回 0；失败返回 1 并设置 LAST_ERR。不在子 shell 中调用。
tg_post() {
    local method=$1 body=$2 attempt resp desc retry
    for attempt in 1 2 3; do
        resp=$(tg_curl "$method" --max-time 15 -H "Content-Type: application/json" \
            --data-binary @- <<<"$body" 2>/dev/null)
        jq -e '.ok == true' >/dev/null 2>&1 <<<"$resp" && return 0

        desc=$(jq -r '.description // empty' <<<"$resp" 2>/dev/null)
        retry=$(jq -r '.parameters.retry_after // empty' <<<"$resp" 2>/dev/null)

        if [[ "$retry" =~ ^[0-9]+$ ]]; then              # 429：按 Telegram 要求的时间等待
            sleep $(( retry > 60 ? 60 : retry + 1 ))
            continue
        fi
        if [[ "$desc" == *"parse entities"* ]]; then     # Markdown 解析失败 → 纯文本重发
            body=$(jq -c 'del(.parse_mode)' <<<"$body")
            continue
        fi
        if [[ -z "$desc" ]]; then                        # 网络错误 → 退避重试
            sleep $(( attempt * 3 ))
            continue
        fi
        break                                            # 其他错误（被封/chat 不存在等）不重试
    done
    LAST_ERR=${desc:-无响应(网络错误?)}
    return 1
}

# 发给所有 Chat ID，任意一个成功即视为成功。发送失败时节流重试，日志只在状态变化时记录。
send_text() {
    local text=$1 id body ok=1 now
    now=$(date +%s)
    if (( SEND_FAIL == 1 )) && (( now - LAST_TRY < 60 )); then
        return 1
    fi
    LAST_TRY=$now
    for id in ${CHAT_IDS//,/ }; do
        body=$(jq -nc --arg c "$id" --arg t "$text" \
            '{chat_id:$c, text:$t, parse_mode:"Markdown", disable_web_page_preview:true}')
        tg_post sendMessage "$body" && ok=0
    done
    if (( ok == 0 )); then
        (( SEND_FAIL == 1 )) && log "INFO: Telegram 发送已恢复"
        SEND_FAIL=0
    else
        (( SEND_FAIL == 0 )) && log "WARN: Telegram 发送失败: $LAST_ERR（将自动重试）"
        SEND_FAIL=1
    fi
    return $ok
}

# ──────────────────────────────────────────
# 数据采集
# ──────────────────────────────────────────

get_cpu_usage() {
    local u1 n1 s1 i1 w1 q1 sq1 st1 u2 n2 s2 i2 w2 q2 sq2 st2
    read -r _ u1 n1 s1 i1 w1 q1 sq1 st1 _ < /proc/stat
    sleep 0.2
    read -r _ u2 n2 s2 i2 w2 q2 sq2 st2 _ < /proc/stat
    local t1=$(( u1 + n1 + s1 + i1 + w1 + q1 + sq1 + st1 ))
    local t2=$(( u2 + n2 + s2 + i2 + w2 + q2 + sq2 + st2 ))
    local dt=$(( t2 - t1 ))
    local di=$(( (i2 + w2) - (i1 + w1) ))
    if (( dt > 0 )); then
        awk -v di="$di" -v dt="$dt" 'BEGIN{printf "%.1f", (1 - di/dt) * 100}'
    else
        echo "N/A"
    fi
}

get_mem_pct() {
    awk '/MemTotal/{t=$2} /MemAvailable/{a=$2} END{ if (t>0) printf "%d", (t-a)*100/t; else print 0 }' /proc/meminfo
}

port_listening() {
    ss -tln 2>/dev/null | awk -v p="$1" '{n=split($4,a,":"); if (a[n]==p) f=1} END{exit !f}'
}

get_report() {
    local up cpu mem_txt disk load dev rx tx extra="" s p
    up=$(uptime -p 2>/dev/null | sed 's/^up //')
    up=${up:-N/A}
    cpu=$(get_cpu_usage)
    [[ "$cpu" =~ ^[0-9.]+$ ]] && cpu="${cpu}%"
    mem_txt=$(awk '/MemTotal/{t=$2} /MemAvailable/{a=$2} END{printf "%d/%d MB (%d%%)", (t-a)/1024, t/1024, (t>0 ? (t-a)*100/t : 0)}' /proc/meminfo)
    disk=$(df -h / 2>/dev/null | awk 'NR==2{printf "%s/%s (%s)", $3, $2, $5}')
    load=$(awk '{printf "%s %s %s", $1, $2, $3}' /proc/loadavg)
    dev=$(ip route 2>/dev/null | awk '/default/{print $5; exit}')
    if [[ -n "$dev" ]]; then
        rx=$(awk -v d="$dev" '$1==d":" {printf "%.2f GB", $2/1073741824}' /proc/net/dev)
        tx=$(awk -v d="$dev" '$1==d":" {printf "%.2f GB", $10/1073741824}' /proc/net/dev)
    fi

    for s in ${WATCH_SERVICES//,/ }; do
        if systemctl is-active --quiet "$s"; then extra+="✅ \`$s\`  "; else extra+="❌ \`$s\`  "; fi
    done
    for p in ${WATCH_PORTS//,/ }; do
        if port_listening "$p"; then extra+="✅ \`:$p\`  "; else extra+="❌ \`:$p\`  "; fi
    done
    [[ -n "$extra" ]] && extra=$'\n'"🔹 监控: $extra"

    cat <<EOF
🖥 *状态报告*
━━━━━━━━━━━━━━━━━━━━━━
📍 \`$NODE_NAME\` ($SERVER_IP)
🔹 CPU: ${cpu}
🔹 内存: ${mem_txt}
🔹 磁盘: ${disk:-N/A}
🔹 负载: $load
🔹 流量: ⬇️ ${rx:-N/A} | ⬆️ ${tx:-N/A}
🔹 运行: $up${extra}
━━━━━━━━━━━━━━━━━━━━━━
🕒 $(date '+%Y-%m-%d %H:%M:%S')
EOF
}

# ──────────────────────────────────────────
# 告警状态机：连续异常 CONFIRM_COUNT 次才告警（防抖）；
# 只有发送成功才记为已告警（失败会自动重试）；持续异常按 REMIND_INTERVAL 提醒；恢复时通知
# 用法: eval_alert <key> <is_bad 0/1> <异常消息> <恢复消息>
# ──────────────────────────────────────────
eval_alert() {
    local key=$1 bad=$2 now
    now=$(date +%s)
    if (( bad == 1 )); then
        BAD_COUNT[$key]=$(( ${BAD_COUNT[$key]:-0} + 1 ))
        if (( BAD_COUNT[$key] >= CONFIRM_COUNT )); then
            if [[ -z "${ALERTED[$key]:-}" ]] || (( now - ${LAST_ALERT[$key]:-0} >= REMIND_INTERVAL )); then
                if send_text "$3"; then
                    ALERTED[$key]=1
                    LAST_ALERT[$key]=$now
                fi
            fi
        fi
    else
        BAD_COUNT[$key]=0
        if [[ -n "${ALERTED[$key]:-}" ]]; then
            if send_text "$4"; then
                unset 'ALERTED[$key]'
            fi
        fi
    fi
}

run_checks() {
    local cores load5 bad mem_pct disk_info s p ts head
    cores=$(nproc)
    ts=$(date '+%m-%d %H:%M:%S')
    head="📍 \`$NODE_NAME\` ($SERVER_IP)"

    # 负载（5 分钟平均）
    load5=$(awk '{print $2}' /proc/loadavg)
    bad=$(awk -v l="$load5" -v c="$cores" -v f="$LOAD_FACTOR" 'BEGIN{print (l > c*f) ? 1 : 0}')
    eval_alert load "$bad" \
        "⚠️ *负载过高*
$head
🔹 5分钟负载: $load5（核心 $cores，阈值 ×$LOAD_FACTOR）
🕒 $ts" \
        "✅ *负载已恢复*
$head
🔹 5分钟负载: $load5
🕒 $ts"

    # 内存
    mem_pct=$(get_mem_pct)
    bad=0; (( mem_pct > MEM_LIMIT )) && bad=1
    eval_alert mem "$bad" \
        "⚠️ *内存占用过高*
$head
🔹 内存: ${mem_pct}%（阈值 ${MEM_LIMIT}%）
🕒 $ts" \
        "✅ *内存已恢复*
$head
🔹 内存: ${mem_pct}%
🕒 $ts"

    # 磁盘（所有真实挂载点）
    disk_info=$(df -P -x tmpfs -x devtmpfs -x squashfs -x overlay -x efivarfs 2>/dev/null | \
        awk -v lim="$DISK_LIMIT" 'NR>1{p=$5; gsub("%","",p); if (p+0 > lim) printf "%s %s%%  ", $6, p}')
    bad=0; [[ -n "$disk_info" ]] && bad=1
    eval_alert disk "$bad" \
        "⚠️ *磁盘占用过高*
$head
🔹 ${disk_info}（阈值 ${DISK_LIMIT}%）
🕒 $ts" \
        "✅ *磁盘已恢复*
$head
🕒 $ts"

    # 指定服务
    for s in ${WATCH_SERVICES//,/ }; do
        bad=1; systemctl is-active --quiet "$s" && bad=0
        eval_alert "svc:$s" "$bad" \
            "🚨 *服务异常*
$head
❌ \`$s\` 未运行
🕒 $ts" \
            "✅ *服务已恢复*
$head
🔹 \`$s\` 已运行
🕒 $ts"
    done

    # 指定端口
    for p in ${WATCH_PORTS//,/ }; do
        bad=1; port_listening "$p" && bad=0
        eval_alert "port:$p" "$bad" \
            "🚨 *端口异常*
$head
❌ 本机端口 \`$p\` 未监听
🕒 $ts" \
            "✅ *端口已恢复*
$head
🔹 端口 \`$p\` 已监听
🕒 $ts"
    done
}

# 心跳：向 healthchecks.io 等外部服务定时 ping，用于发现"整机宕机/断网"
heartbeat() {
    [[ -z "${HEARTBEAT_URL:-}" ]] && return
    local now
    now=$(date +%s)
    (( now - LAST_HB < HB_INTERVAL )) && return
    LAST_HB=$now
    if curl -fsS -m 10 -o /dev/null -K <(printf 'url = "%s"\n' "$HEARTBEAT_URL") 2>/dev/null; then
        (( HB_FAIL == 1 )) && log "INFO: 心跳已恢复"
        HB_FAIL=0
    else
        (( HB_FAIL == 0 )) && log "WARN: 心跳请求失败（将继续重试，不再重复记录）"
        HB_FAIL=1
    fi
}

# ──────────────────────────────────────────
# 入口
# ──────────────────────────────────────────

if [[ -z "$TOKEN" || -z "$CHAT_IDS" ]]; then
    log "ERROR: tg_probe.conf 中缺少 TOKEN 或 CHAT_IDS，退出"
    exit 1
fi

SERVER_IP=$(get_public_ip || echo "未知")

# 安装时的连通性测试：bash tg_probe.sh test
if [[ "${1:-}" == "test" ]]; then
    if send_text "✅ *探针测试消息*
📍 \`$NODE_NAME\` ($SERVER_IP)
🕒 $(date '+%Y-%m-%d %H:%M:%S')"; then
        echo "测试消息发送成功"
        exit 0
    fi
    echo "发送失败: $LAST_ERR"
    exit 1
fi

# 多机同时启动时错开几秒，避免瞬间触发 Telegram 限流
sleep $(( RANDOM % 5 ))
send_text "🟢 *探针已启动*
📍 \`$NODE_NAME\` ($SERVER_IP)
🔹 系统已运行: $(uptime -p 2>/dev/null | sed 's/^up //')
🕒 $(date '+%Y-%m-%d %H:%M:%S')"

NEXT_PUSH=0
if [[ "$PUSH_INTERVAL" =~ ^[0-9]+$ ]] && (( PUSH_INTERVAL > 0 )); then
    NEXT_PUSH=$(( $(date +%s) + 10 + RANDOM % 110 ))   # 首次报告随机延后，多机错峰
fi

while true; do
    heartbeat
    now=$(date +%s)

    if (( now - LAST_CHECK >= 30 )); then
        LAST_CHECK=$now
        if [[ "$SERVER_IP" == "未知" ]] && (( now - LAST_IP_TRY > 300 )); then
            LAST_IP_TRY=$now
            SERVER_IP=$(get_public_ip || echo "未知")
        fi
        run_checks
    fi

    if (( NEXT_PUSH > 0 && now >= NEXT_PUSH )); then
        sleep $(( RANDOM % 10 ))
        if send_text "$(get_report)"; then
            NEXT_PUSH=$(( now + PUSH_INTERVAL * 60 ))
        else
            NEXT_PUSH=$(( now + 120 ))                 # 发送失败 2 分钟后重试
        fi
    fi

    sleep 10
done
PROBE_EOF

    chmod 700 "$PROBE_SCRIPT"

    echo -e "${YELLOW}正在发送测试消息...${PLAIN}"
    if ! bash "$PROBE_SCRIPT" test; then
        echo -e "${RED}✘ 测试消息发送失败，探针未启动。请确认：${PLAIN}"
        echo "  1) 已在 Telegram 里对该 Bot 发送过 /start（群组需先把 Bot 拉进群）"
        echo "  2) Chat ID 填写正确"
        return 1
    fi

    cat > "$PROBE_SERVICE" <<EOF
[Unit]
Description=Telegram Probe (notify-only)
After=network-online.target
Wants=network-online.target
# 崩溃循环保护：60 秒内连续失败 5 次则停止重启
StartLimitIntervalSec=60
StartLimitBurst=5

[Service]
ExecStart=/bin/bash $PROBE_SCRIPT
Restart=always
RestartSec=5
Nice=10
StandardOutput=journal
StandardError=journal
SyslogIdentifier=tg-probe

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable tg-probe
    systemctl restart tg-probe
    echo -e "${GREEN}✔ 探针已启动：$P_NAME${PLAIN}"
    echo -e "${CYAN}阈值可编辑 $PROBE_CONF 后执行 systemctl restart tg-probe${PLAIN}"
    return 0
}

uninstall_probe() {
    echo -e "${YELLOW}正在卸载探针...${PLAIN}"
    systemctl stop tg-probe 2>/dev/null
    systemctl disable tg-probe 2>/dev/null
    rm -f "$PROBE_SERVICE"
    systemctl daemon-reload
    systemctl reset-failed 2>/dev/null
    rm -rf "$PROBE_DIR"
    echo -e "${GREEN}✔ 探针已卸载${PLAIN}"
}

uninstall_bot() {
    echo -e "${YELLOW}正在卸载机器人...${PLAIN}"
    systemctl stop tg-bot 2>/dev/null
    systemctl disable tg-bot 2>/dev/null
    rm -f "$BOT_SERVICE"
    systemctl daemon-reload
    systemctl reset-failed 2>/dev/null
    rm -rf "$STATE_DIR"
    rm -f "$BOT_SCRIPT" "$BOT_CONF" "$OFFSET_FILE"
    echo -e "${GREEN}✔ 卸载完成（links/、config.json 及其中的 clash_api 配置已保留）${PLAIN}"
}

update_bot() {
    echo -e "${YELLOW}将从以下地址下载并替换当前脚本（该脚本以 root 运行，请确认来源可信）：${PLAIN}"
    echo "$UPDATE_URL"
    read -rp "继续？[y/N] " yn
    [[ "$yn" =~ ^[Yy]$ ]] || return

    local tmp
    tmp=$(mktemp "$(dirname "$0")/.update.XXXXXX")
    if curl -fsSL --max-time 30 "$UPDATE_URL" -o "$tmp" \
        && head -n1 "$tmp" | grep -q '^#!/bin/bash' \
        && bash -n "$tmp" 2>/dev/null; then
        chmod +x "$tmp"
        cp -p "$0" "$0.bak"
        mv "$tmp" "$0"      # 同目录 rename，不会破坏正在运行的脚本
        echo -e "${GREEN}✔ 已更新（旧版本备份为 $0.bak），请重新运行并选择安装以更新后台服务${PLAIN}"
        exit 0
    fi
    rm -f "$tmp"
    echo -e "${RED}✘ 下载失败或内容校验未通过，当前脚本未改动${PLAIN}"
}

show_menu() {
    clear
    echo -e "${CYAN}================================${PLAIN}"
    echo -e "${GREEN}   Telegram Bot/探针 管理面板 v2.2   ${PLAIN}"
    echo -e "${CYAN}================================${PLAIN}"
    echo -e "1. 安装/重装 完整管理机器人 (sing-box)"
    echo -e "2. 安装/重装 ${GREEN}纯探针${PLAIN} (多机，仅通知)"
    echo -e "3. ${YELLOW}更新脚本${PLAIN}"
    echo -e "4. ${RED}查看运行日志${PLAIN}"
    echo -e "5. 修改 API 监听端口"
    echo -e "6. 卸载管理机器人"
    echo -e "7. 卸载探针"
    echo -e "8. 降低 sing-box 日志量"
    echo -e "0. 退出"
    echo -e "${CYAN}--------------------------------${PLAIN}"
    read -rp "请输入选项 [0-8]: " choice
    case $choice in
        1) install_bot ;;
        2) install_probe ;;
        3) update_bot ;;
        4) view_logs ;;
        5) change_api_port ;;
        6) uninstall_bot ;;
        7) uninstall_probe ;;
        8) tune_logs ;;
        *) exit 0 ;;
    esac
    echo
    read -rp "按回车返回菜单..." _
}

if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}✘ 请使用 root 运行${PLAIN}"
    exit 1
fi

if [[ "${1:-}" == "probe" ]]; then
    install_probe
    exit $?
fi

while true; do
    show_menu
done
