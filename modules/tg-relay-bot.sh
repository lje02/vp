#!/usr/bin/env bash
# ╔══════════════════════════════════════════════════════╗
# ║     Telegram 客服中转机器人 v3  — 一键安装脚本       ║
# ║     支持: Ubuntu / Debian / CentOS / RHEL / Fedora   ║
# ╚══════════════════════════════════════════════════════╝
#
# 交互安装:   sudo bash tg-relay-bot.sh
# 非交互安装: sudo BOT_TOKEN=xxx OWNER_ID=123 ANONYMOUS_MODE=n bash tg-relay-bot.sh

set -Eeuo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

INSTALL_DIR="/opt/tg-relay-bot"
DATA_DIR="${INSTALL_DIR}/data"
SERVICE_NAME="tg-relay-bot"
SERVICE_USER="tgbot"
ENV_FILE="/etc/${SERVICE_NAME}.env"
PTB_VERSION="21.6"

info()    { echo -e "${BLUE}[INFO]${NC} $*"; }
success() { echo -e "${GREEN}[✓]${NC} $*"; }
warn()    { echo -e "${YELLOW}[!]${NC} $*"; }
error()   { echo -e "${RED}[✗]${NC} $*" >&2; exit 1; }
step()    { echo -e "\n${BOLD}${CYAN}━━━ $* ━━━${NC}"; }

trap 'echo -e "\n${RED}[✗]${NC} 第 ${LINENO} 行执行失败: ${BASH_COMMAND}" >&2' ERR

banner() {
cat << 'EOF'

  ████████╗ ██████╗     ██████╗  ██████╗ ████████╗
     ██╔══╝██╔════╝     ██╔══██╗██╔═══██╗╚══██╔══╝
     ██║   ██║  ███╗    ██████╔╝██║   ██║   ██║
     ██║   ██║   ██║    ██╔══██╗██║   ██║   ██║
     ██║   ╚██████╔╝    ██████╔╝╚██████╔╝   ██║
     ╚═╝    ╚═════╝     ╚═════╝  ╚═════╝    ╚═╝

      Telegram 客服中转机器人 v3 — 一键安装程序
      功能：消息中转 · 全媒体 · 屏蔽拉黑 · 会话管理
EOF
echo ""
}

# ─────────────────────────── 环境检查 ───────────────────────────

preflight() {
    [[ $EUID -eq 0 ]] || error "请用 root 权限运行: sudo bash tg-relay-bot.sh"
    if ! command -v systemctl >/dev/null 2>&1 || [[ ! -d /run/systemd/system ]]; then
        error "未检测到正在运行的 systemd，本脚本依赖 systemd 管理服务。"
    fi

    if   command -v apt-get >/dev/null 2>&1; then PM="apt"
    elif command -v dnf     >/dev/null 2>&1; then PM="dnf"
    elif command -v yum     >/dev/null 2>&1; then PM="yum"
    else PM=""; fi

    local os_name="未知"
    if [[ -r /etc/os-release ]]; then
        os_name=$(. /etc/os-release; echo "${PRETTY_NAME:-${ID:-linux}}")
    fi
    info "操作系统: ${os_name}  (包管理器: ${PM:-无})"
}

pkg_install() {
    case "$PM" in
        apt) DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" ;;
        dnf) dnf install -y -q "$@" ;;
        yum) yum install -y -q "$@" ;;
        *)   return 1 ;;
    esac
}

py_ok() {
    "$1" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' 2>/dev/null
}

find_python() {
    local c
    for c in python3.13 python3.12 python3.11 python3.10 python3.9 python3; do
        if command -v "$c" >/dev/null 2>&1 && py_ok "$c"; then
            PYTHON_CMD=$(command -v "$c"); return 0
        fi
    done
    return 1
}

install_deps() {
    step "安装系统依赖"
    [[ -n "$PM" ]] || warn "未识别包管理器，跳过系统依赖安装"
    if [[ "$PM" == "apt" ]]; then apt-get update -qq; fi

    command -v curl >/dev/null 2>&1 || pkg_install curl ca-certificates || warn "curl 安装失败（仅影响 Token 在线校验）"

    if ! find_python; then
        warn "未找到 Python 3.9+，尝试自动安装..."
        case "$PM" in
            apt)     pkg_install python3 python3-pip python3-venv ;;
            dnf|yum) pkg_install python3.11 python3.11-pip || pkg_install python3 python3-pip ;;
        esac || true
        find_python || error "需要 Python 3.9 或更高版本，请手动安装后重试。"
    fi

    local ver
    ver=$("$PYTHON_CMD" -c 'import sys; print(f"{sys.version_info.major}.{sys.version_info.minor}")')
    if ! "$PYTHON_CMD" -c 'import venv, ensurepip' >/dev/null 2>&1; then
        if [[ "$PM" == "apt" ]]; then
            pkg_install "python${ver}-venv" python3-pip || pkg_install python3-venv python3-pip || true
        fi
    fi
    success "Python ${ver} (${PYTHON_CMD})"
}

# ─────────────────────────── 交互配置 ───────────────────────────

# 读取配置项；文件不存在或无此项时输出空且返回 0（避免 set -e/pipefail 误中止）
env_get() {
    [[ -r "$ENV_FILE" ]] || return 0
    sed -n "s/^$1=//p;T;q" "$ENV_FILE"
}

# 返回: 0=有效  1=被拒绝  2=网络不可达
verify_token() {
    local resp
    resp=$(curl -sS --max-time 10 -K - 2>/dev/null \
        <<<"url = \"https://api.telegram.org/bot${BOT_TOKEN}/getMe\"") || return 2
    if [[ "$resp" == *'"ok":true'* ]]; then
        BOT_USERNAME=$(sed -n 's/.*"username":"\([^"]*\)".*/\1/p' <<<"$resp")
        return 0
    fi
    return 1
}

collect_config() {
    step "配置机器人参数"
    KEEP_CONFIG=0
    BOT_USERNAME=""

    # 升级场景：已有配置则默认沿用
    if [[ -f "$ENV_FILE" && -z "${BOT_TOKEN:-}" ]]; then
        local keep="Y"
        if [[ -t 0 ]]; then
            read -rp "  检测到已有配置，是否保留? [Y/n]: " keep
        fi
        if [[ ! "$keep" =~ ^[Nn]$ ]]; then
            KEEP_CONFIG=1
            OWNER_ID=$(env_get OWNER_ID)
            ANONYMOUS_MODE=$(env_get ANONYMOUS_MODE)
            success "沿用已有配置（${ENV_FILE}）"
            return 0
        fi
    fi

    if [[ ! -t 0 && ( -z "${BOT_TOKEN:-}" || -z "${OWNER_ID:-}" ) ]]; then
        error "非交互模式请通过环境变量提供 BOT_TOKEN 和 OWNER_ID"
    fi

    # ① Token
    echo -e "\n${BOLD}① Bot Token${NC}（去 @BotFather → /newbot 创建）\n"
    local rc
    while true; do
        if [[ -z "${BOT_TOKEN:-}" ]]; then read -rp "  Token: " BOT_TOKEN; fi
        BOT_TOKEN=${BOT_TOKEN//[[:space:]]/}
        if [[ "$BOT_TOKEN" =~ ^[0-9]+:[A-Za-z0-9_-]{35,}$ ]]; then
            rc=0; verify_token || rc=$?
            case $rc in
                0) success "Token 有效 ✓  机器人: @${BOT_USERNAME}"; break ;;
                1) warn "Token 被 Telegram 拒绝（输入有误或已被撤销）" ;;
                *) warn "无法连接 Telegram API，跳过在线校验"; break ;;
            esac
        else
            warn "格式不正确，示例: 123456789:ABCdef..."
        fi
        [[ -t 0 ]] || error "Token 无效"
        BOT_TOKEN=""
    done

    # ② 主人 ID
    echo -e "\n${BOLD}② 绑定主人的 Telegram 用户 ID${NC}"
    echo -e "   所有用户消息都会转发给这个账号"
    echo -e "   查询方法：给 ${CYAN}@userinfobot${NC} 发任意消息\n"
    while true; do
        if [[ -z "${OWNER_ID:-}" ]]; then read -rp "  主人 ID: " OWNER_ID; fi
        OWNER_ID=${OWNER_ID//[[:space:]]/}
        if [[ "$OWNER_ID" =~ ^[0-9]+$ ]]; then success "主人 ID: ${OWNER_ID} ✓"; break; fi
        warn "ID 必须是纯数字"
        [[ -t 0 ]] || error "OWNER_ID 无效"
        OWNER_ID=""
    done

    # ③ 匿名模式
    echo -e "\n${BOLD}③ 匿名模式${NC}"
    echo -e "   ${GREEN}y${NC} = 匿名  主人只看到匿名编号，界面中不出现真实 ID/用户名"
    echo -e "   ${YELLOW}n${NC} = 实名  主人能看到来信者名字和用户名（推荐）\n"
    local anon="${ANONYMOUS_MODE:-}"
    if [[ -z "$anon" ]]; then read -rp "  启用匿名? [y/N]: " anon; fi
    case "${anon,,}" in
        y|yes|true|1) ANONYMOUS_MODE="true";  info "匿名模式 ✓" ;;
        *)            ANONYMOUS_MODE="false"; info "实名模式 ✓" ;;
    esac
}

# ─────────────────────────── 写入文件 ───────────────────────────

write_env() {
    (( KEEP_CONFIG )) && return 0
    local salt
    salt=$(env_get ANON_SALT)
    [[ -n "$salt" ]] || salt=$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')

    ( umask 077
      cat > "$ENV_FILE" << EOF
BOT_TOKEN=${BOT_TOKEN}
OWNER_ID=${OWNER_ID}
ANONYMOUS_MODE=${ANONYMOUS_MODE}
ANON_SALT=${salt}
DB_PATH=${DATA_DIR}/chat.db
EOF
    )
    chown root:root "$ENV_FILE"; chmod 600 "$ENV_FILE"
    success "配置已写入 ${ENV_FILE}（权限 600）"
}

write_files() {
    step "写入程序文件"

    if systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
        systemctl stop "$SERVICE_NAME"
    fi

    if ! id -u "$SERVICE_USER" >/dev/null 2>&1; then
        useradd --system --no-create-home --home-dir "$INSTALL_DIR" \
                --shell "$(command -v nologin || echo /sbin/nologin)" "$SERVICE_USER"
    fi

    install -d -m 750 -o root -g "$SERVICE_USER" "$INSTALL_DIR"
    install -d -m 700 -o "$SERVICE_USER" -g "$SERVICE_USER" "$DATA_DIR"

    # 从旧版本迁移数据库，并清除含明文 Token 的旧 config.py
    if [[ -f "$INSTALL_DIR/chat.db" && ! -f "$DATA_DIR/chat.db" ]]; then
        mv "$INSTALL_DIR"/chat.db* "$DATA_DIR"/
        chown "$SERVICE_USER:$SERVICE_USER" "$DATA_DIR"/chat.db*
        info "已迁移旧版数据库"
    fi
    rm -f "$INSTALL_DIR/config.py"

    echo "python-telegram-bot[job-queue]==${PTB_VERSION}" > "$INSTALL_DIR/requirements.txt"

    cat > "$INSTALL_DIR/bot.py" << 'BOTEOF'
"""
Telegram 客服中转机器人 v3
══════════════════════════════════════════════════════
  • 用户消息 → 复制给主人（附快捷按钮），主人回复该消息 → 回给原用户
  • 使用 copyMessage，一次调用覆盖所有消息类型，保留 caption 格式
  • 黑名单 / 会话管理 / 限流 / 匿名模式（别名 + 命令均不暴露真实 ID）
  • 卡片：文字合并为单气泡 · 连发免重复头部 · 🆕新会话 · ✏️编辑提醒 · 回复/结束/拉黑按钮
══════════════════════════════════════════════════════
"""
from __future__ import annotations

import asyncio
import functools
import hashlib
import hmac
import html
import logging
import os
import sqlite3
import time
from collections import deque
from typing import Optional

from telegram import (
    BotCommand, BotCommandScopeChat, InlineKeyboardButton,
    InlineKeyboardMarkup, LinkPreviewOptions, Update, constants,
)
from telegram.error import BadRequest, Forbidden, TelegramError
from telegram.ext import (
    Application, CallbackQueryHandler, CommandHandler,
    ContextTypes, MessageHandler, filters,
)

# ══════════════════════════════════════════════════════
#  配置（来自环境变量，由 systemd EnvironmentFile 注入）
# ══════════════════════════════════════════════════════

BOT_TOKEN = os.environ["BOT_TOKEN"]
OWNER_ID = int(os.environ["OWNER_ID"])
ANONYMOUS_MODE = os.environ.get("ANONYMOUS_MODE", "false").strip().lower() in {"1", "true", "yes", "y"}
ANON_SALT = (os.environ.get("ANON_SALT") or BOT_TOKEN).encode()
DB_PATH = os.environ.get("DB_PATH", "chat.db")
MSG_MAP_TTL_DAYS = int(os.environ.get("MSG_MAP_TTL_DAYS", "30"))
RATE_MAX = int(os.environ.get("RATE_MAX", "20"))        # 窗口内最多消息数
RATE_WINDOW = int(os.environ.get("RATE_WINDOW", "30"))  # 窗口秒数
BURST_SECONDS = int(os.environ.get("BURST_SECONDS", "60"))  # 同一用户连发：此窗口内只带一次头部
TEXT_CARD_LIMIT = 3800  # 文字合并进卡片的长度上限（Telegram 单条上限 4096）

logging.basicConfig(format="%(asctime)s [%(levelname)s] %(message)s", level=logging.INFO)
logging.getLogger("httpx").setLevel(logging.WARNING)  # 避免日志里出现带 Token 的请求 URL
logger = logging.getLogger("relay")

# ══════════════════════════════════════════════════════
#  数据库（单连接；PTB 的 handler 都在同一事件循环线程里串行执行）
# ══════════════════════════════════════════════════════

_conn: Optional[sqlite3.Connection] = None


def db() -> sqlite3.Connection:
    global _conn
    if _conn is None:
        os.makedirs(os.path.dirname(os.path.abspath(DB_PATH)), exist_ok=True)
        _conn = sqlite3.connect(DB_PATH, timeout=10)
        _conn.row_factory = sqlite3.Row
        _conn.execute("PRAGMA journal_mode=WAL")
        _conn.execute("PRAGMA synchronous=NORMAL")
    return _conn


def init_db() -> None:
    with db() as c:
        c.executescript("""
        CREATE TABLE IF NOT EXISTS sessions (
            user_id     INTEGER PRIMARY KEY,
            username    TEXT,
            first_name  TEXT,
            status      TEXT    DEFAULT 'active',
            started_at  TEXT    DEFAULT (datetime('now','localtime')),
            last_msg_at TEXT    DEFAULT (datetime('now','localtime')),
            ended_at    TEXT,
            msg_count   INTEGER DEFAULT 0
        );
        CREATE TABLE IF NOT EXISTS reply_target (
            id      INTEGER PRIMARY KEY CHECK (id=1),
            user_id INTEGER
        );
        CREATE TABLE IF NOT EXISTS msg_map (
            owner_msg_id INTEGER PRIMARY KEY,
            user_id      INTEGER NOT NULL,
            created_at   TEXT DEFAULT (datetime('now','localtime'))
        );
        CREATE INDEX IF NOT EXISTS idx_msg_map_created ON msg_map(created_at);
        CREATE TABLE IF NOT EXISTS blocklist (
            user_id    INTEGER PRIMARY KEY,
            blocked_at TEXT DEFAULT (datetime('now','localtime')),
            reason     TEXT
        );
        """)


def upsert_session(user, inc: int = 0) -> bool:
    """创建/重开会话；inc=1 表示同时记一条消息。
    返回是否“新会话”（首次来信 / 会话被结束后重开），用于卡片上的 🆕 标记。"""
    prev = get_session_info(user.id)
    is_new = prev is None or prev["status"] != "active" or prev["msg_count"] == 0
    with db() as c:
        c.execute("""
            INSERT INTO sessions (user_id, username, first_name, status, msg_count)
            VALUES (?,?,?,'active',?)
            ON CONFLICT(user_id) DO UPDATE SET
                username    = excluded.username,
                first_name  = excluded.first_name,
                started_at  = CASE WHEN status != 'active'
                              THEN datetime('now','localtime') ELSE started_at END,
                status      = 'active',
                ended_at    = NULL,
                last_msg_at = CASE WHEN excluded.msg_count > 0
                              THEN datetime('now','localtime') ELSE last_msg_at END,
                msg_count   = msg_count + excluded.msg_count
        """, (user.id, user.username, user.first_name, inc))
    return is_new


def open_session_for(user_id: int) -> None:
    with db() as c:
        c.execute("""
            INSERT INTO sessions (user_id, status) VALUES (?,'active')
            ON CONFLICT(user_id) DO UPDATE SET
                started_at = CASE WHEN status != 'active'
                             THEN datetime('now','localtime') ELSE started_at END,
                status     = 'active',
                ended_at   = NULL
        """, (user_id,))


def close_session(user_id: int) -> None:
    with db() as c:
        c.execute("UPDATE sessions SET status='closed', ended_at=datetime('now','localtime')"
                  " WHERE user_id=? AND status='active'", (user_id,))


def close_all_sessions() -> None:
    with db() as c:
        c.execute("UPDATE sessions SET status='closed', ended_at=datetime('now','localtime')"
                  " WHERE status='active'")


def is_active(user_id: int) -> bool:
    row = db().execute("SELECT status FROM sessions WHERE user_id=?", (user_id,)).fetchone()
    return row is not None and row["status"] == "active"


def get_session_info(user_id: int):
    return db().execute("SELECT * FROM sessions WHERE user_id=?", (user_id,)).fetchone()


def get_active_sessions():
    return db().execute(
        "SELECT * FROM sessions WHERE status='active' ORDER BY last_msg_at DESC").fetchall()


def set_reply_target(user_id: int) -> None:
    with db() as c:
        c.execute("INSERT INTO reply_target (id, user_id) VALUES (1,?) "
                  "ON CONFLICT(id) DO UPDATE SET user_id=excluded.user_id", (user_id,))


def get_reply_target() -> Optional[int]:
    row = db().execute("SELECT user_id FROM reply_target WHERE id=1").fetchone()
    return row["user_id"] if row else None


def clear_reply_target(only_if: Optional[int] = None) -> None:
    """清除回复目标；only_if 指定时，仅当当前目标等于它才清除。"""
    with db() as c:
        if only_if is None:
            c.execute("DELETE FROM reply_target WHERE id=1")
        else:
            c.execute("DELETE FROM reply_target WHERE id=1 AND user_id=?", (only_if,))


def save_msg_map(owner_msg_ids, user_id: int) -> None:
    with db() as c:
        c.executemany("INSERT OR REPLACE INTO msg_map (owner_msg_id, user_id) VALUES (?,?)",
                      [(mid, user_id) for mid in owner_msg_ids if mid])


def lookup_user(owner_msg_id: int) -> Optional[int]:
    row = db().execute("SELECT user_id FROM msg_map WHERE owner_msg_id=?", (owner_msg_id,)).fetchone()
    return row["user_id"] if row else None


def purge_msg_map() -> int:
    with db() as c:
        cur = c.execute("DELETE FROM msg_map WHERE created_at < datetime('now','localtime',?)",
                        (f"-{MSG_MAP_TTL_DAYS} days",))
        return cur.rowcount


def block_user(user_id: int, reason: str = "") -> None:
    with db() as c:
        c.execute("INSERT OR REPLACE INTO blocklist (user_id, reason) VALUES (?,?)", (user_id, reason))
        c.execute("UPDATE sessions SET status='blocked' WHERE user_id=?", (user_id,))


def unblock_user(user_id: int) -> None:
    with db() as c:
        c.execute("DELETE FROM blocklist WHERE user_id=?", (user_id,))
        c.execute("UPDATE sessions SET status='closed' WHERE user_id=? AND status='blocked'", (user_id,))


def is_blocked(user_id: int) -> bool:
    return db().execute("SELECT 1 FROM blocklist WHERE user_id=?", (user_id,)).fetchone() is not None


def get_blocklist():
    return db().execute("""
        SELECT bl.user_id, bl.blocked_at, bl.reason, s.first_name, s.username
        FROM blocklist bl LEFT JOIN sessions s ON bl.user_id = s.user_id
        ORDER BY bl.blocked_at DESC
    """).fetchall()

# ══════════════════════════════════════════════════════
#  显示辅助（匿名模式下全程不暴露真实 ID / 姓名）
# ══════════════════════════════════════════════════════

def esc(s) -> str:
    return html.escape(str(s if s is not None else ""), quote=False)


def alias(uid: int) -> str:
    """带密钥的匿名别名（HMAC），无法通过枚举用户 ID 反推。"""
    return hmac.new(ANON_SALT, str(uid).encode(), hashlib.sha256).hexdigest()[:8].upper()


def ref(uid: int) -> str:
    """命令里用来指代用户的标识：匿名模式为别名，否则为真实 ID。"""
    return alias(uid) if ANONYMOUS_MODE else str(uid)


def resolve_uid(arg: str) -> Optional[int]:
    arg = arg.strip().lstrip("#")
    if arg.isdigit():
        return int(arg)
    if ANONYMOUS_MODE:
        wanted = arg.upper()
        rows = db().execute("SELECT user_id FROM sessions UNION SELECT user_id FROM blocklist")
        for r in rows:
            if alias(r[0]) == wanted:
                return r[0]
    return None


def who(uid: int, first_name=None, last_name=None, username=None) -> str:
    """返回已做 HTML 转义的显示名。"""
    if ANONYMOUS_MODE:
        return f"匿名用户 #{alias(uid)}"
    name = " ".join(p for p in (first_name, last_name) if p) or f"用户{uid}"
    if username:
        name += f" (@{username})"
    return esc(name)


def who_user(user) -> str:
    return who(user.id, user.first_name, user.last_name, user.username)


def who_row(row, uid: Optional[int] = None) -> str:
    uid = uid if uid is not None else row["user_id"]
    return who(uid, row["first_name"], None, row["username"])


def who_uid(uid: int) -> str:
    row = get_session_info(uid)
    return who_row(row, uid) if row else who(uid)


MEDIA_KINDS = [
    ("text", "💬", "文字"), ("photo", "🖼", "图片"), ("animation", "🎞", "GIF/动画"),
    ("video", "🎬", "视频"), ("voice", "🎤", "语音"), ("audio", "🎵", "音频"),
    ("document", "📎", "文件"), ("sticker", "😄", "贴纸"), ("video_note", "⭕", "视频留言"),
    ("venue", "🏠", "地点"), ("location", "📍", "位置"), ("contact", "👤", "联系人"),
    ("poll", "📊", "投票"), ("dice", "🎲", "骰子"),
]


def msg_kind(msg):
    for attr, icon, label in MEDIA_KINDS:
        if getattr(msg, attr, None):
            return icon, label
    return "📦", "其他"


def action_kb(uid: int, blocked: bool = False) -> InlineKeyboardMarkup:
    if blocked:
        return InlineKeyboardMarkup([[InlineKeyboardButton("♻️ 解除拉黑", callback_data=f"unblock:{uid}")]])
    return InlineKeyboardMarkup([[
        InlineKeyboardButton("🎯 回复", callback_data=f"target:{uid}"),
        InlineKeyboardButton("📴 结束", callback_data=f"end:{uid}"),
        InlineKeyboardButton("🚫 拉黑", callback_data=f"block:{uid}"),
    ]])


def user_link(user) -> str:
    """可点击的用户名（实名模式）：有用户名走 t.me，否则走 tg://user；匿名模式只显示别名。"""
    label = who_user(user)
    if ANONYMOUS_MODE:
        return label
    url = f"https://t.me/{user.username}" if user.username else f"tg://user?id={user.id}"
    return f'<a href="{html.escape(url, quote=True)}">{label}</a>'


def build_header(user, icon: str, is_new: bool, edited: bool) -> str:
    """单行头部：[🆕][✏️ 已编辑] 类型图标 姓名(可点) · ID"""
    lead = ("🆕 " if is_new else "") + ("✏️ 已编辑 " if edited else "")
    line = f"{lead}{icon} {user_link(user)}"
    if not ANONYMOUS_MODE:
        line += f" · <code>{user.id}</code>"
    return line


# 连发合并：同一用户 BURST_SECONDS 内连续来信，只有第一条带头部卡片
_burst = {"uid": None, "ts": 0.0}


def need_header(uid: int) -> bool:
    return not (_burst["uid"] == uid and time.monotonic() - _burst["ts"] <= BURST_SECONDS)


def mark_burst(uid: int) -> None:
    _burst["uid"], _burst["ts"] = uid, time.monotonic()


async def ack(msg, fallback_text: str) -> None:
    """用 👍 表情确认；失败（如客户端不支持）才回文字。"""
    try:
        await msg.set_reaction("👍")
    except TelegramError:
        try:
            await msg.reply_text(fallback_text)
        except TelegramError:
            pass


# ══════════════════════════════════════════════════════
#  限流（内存）
# ══════════════════════════════════════════════════════

_hits: dict[int, deque] = {}


def rate_check(uid: int) -> int:
    """0=放行  1=刚触发（需提示一次）  2=持续被限（静默丢弃）"""
    now = time.monotonic()
    q = _hits.setdefault(uid, deque())
    while q and now - q[0] > RATE_WINDOW:
        q.popleft()
    if len(q) >= RATE_MAX:
        first = len(q) == RATE_MAX
        q.append(now)  # 持续刷屏会延长封锁
        return 1 if first else 2
    q.append(now)
    return 0


def owner_only(fn):
    @functools.wraps(fn)
    async def wrapper(update: Update, context: ContextTypes.DEFAULT_TYPE):
        if update.effective_user is None or update.effective_user.id != OWNER_ID:
            return  # 对非主人静默，不暴露管理命令的存在
        return await fn(update, context)
    return wrapper

# ══════════════════════════════════════════════════════
#  命令
# ══════════════════════════════════════════════════════

END_TEXT = "📴 对话已结束。\n如需再次联系，直接发消息即可重新开始。"


async def cmd_start(update: Update, context: ContextTypes.DEFAULT_TYPE):
    user = update.effective_user
    if user.id == OWNER_ID:
        await update.message.reply_html(
            "🤖 <b>客服中转机器人 v3 已就绪</b>\n"
            "══════════════════════════\n"
            "📥 用户发来消息后你会收到卡片通知\n\n"
            "<b>📨 回复方式：</b>\n"
            "  ➤ 直接<b>回复</b>转发过来的消息（推荐）\n"
            "  ➤ /r 用户ID — 手动指定，再直接发\n\n"
            "<b>📋 会话：</b>  /sessions · /end · /endall\n"
            "<b>🚫 黑名单：</b>/block · /unblock · /blocklist\n"
            "<b>❓ 帮助：</b>  /help"
        )
        return
    if is_blocked(user.id):
        await update.message.reply_text("⚠️ 你无法使用此服务。")
        return
    upsert_session(user)
    await update.message.reply_html(
        f"👋 你好，<b>{esc(user.first_name)}</b>！\n\n"
        "直接发消息给我，我会帮你转达。\n"
        "对方回复后，我也会发给你。\n\n"
        "支持：文字、图片、GIF、视频、语音、文件等。\n\n"
        "/end — 结束对话   /help — 帮助"
    )


async def cmd_help(update: Update, context: ContextTypes.DEFAULT_TYPE):
    if update.effective_user.id == OWNER_ID:
        id_hint = "匿名编号" if ANONYMOUS_MODE else "用户ID"
        await update.message.reply_html(
            "📖 <b>主人操作手册</b>\n"
            "══════════════════════════\n\n"
            "<b>📨 回复用户：</b>\n"
            "  回复转发消息（自动识别用户）\n"
            f"  <code>/r {id_hint}</code> 手动指定，之后直接发消息\n\n"
            "<b>📋 会话管理：</b>\n"
            "  <code>/sessions</code>   查看活跃用户\n"
            "  <code>/r</code>          查看当前回复目标\n"
            f"  <code>/end [{id_hint}]</code>  结束某用户对话\n"
            "  <code>/endall</code>     结束全部对话\n\n"
            "<b>🚫 黑名单：</b>\n"
            f"  <code>/block {id_hint} [原因]</code>\n"
            f"  <code>/unblock {id_hint}</code>\n"
            "  <code>/blocklist</code>\n\n"
            "<i>提示：回复的目标消息必须是近 "
            f"{MSG_MAP_TTL_DAYS} 天内的转发消息。</i>"
        )
    else:
        await update.message.reply_html(
            "📖 <b>使用说明</b>\n"
            "══════════════════════════\n\n"
            "直接发任意消息给我，我会转达给对方。\n"
            "支持：文字、图片、视频、语音、文件等。\n\n"
            "/end  — 结束当前对话\n"
            "/start — 重新开始"
        )


async def cmd_end(update: Update, context: ContextTypes.DEFAULT_TYPE):
    user = update.effective_user
    if user.id == OWNER_ID:
        if context.args:
            uid = resolve_uid(context.args[0])
            if uid is None:
                await update.message.reply_text("❌ 找不到该用户，用法: /end 用户ID")
                return
        else:
            uid = get_reply_target()
            if uid is None:
                await update.message.reply_text("❌ 请指定用户，用法: /end 用户ID")
                return
        close_session(uid)
        clear_reply_target(only_if=uid)
        await update.message.reply_html(f"✅ 已结束与 <b>{who_uid(uid)}</b> 的对话。")
        try:
            await context.bot.send_message(chat_id=uid, text=END_TEXT)
        except TelegramError:
            pass
        return

    if not is_active(user.id):
        await update.message.reply_text("❌ 你当前没有活跃的对话。")
        return
    close_session(user.id)
    await update.message.reply_text("✅ 对话已结束。\n如需再次联系，直接发消息即可重新开始。")
    try:
        await context.bot.send_message(
            chat_id=OWNER_ID,
            text=("📴 <b>用户主动结束了对话</b>\n━━━━━━━━━━━━━━━━━━\n"
                  f"👤 {who_user(user)}"
                  + ("" if ANONYMOUS_MODE else f"\n🆔 <code>{user.id}</code>")),
            parse_mode=constants.ParseMode.HTML,
        )
    except TelegramError:
        pass


@owner_only
async def cmd_endall(update: Update, context: ContextTypes.DEFAULT_TYPE):
    rows = get_active_sessions()
    close_all_sessions()
    clear_reply_target()
    for row in rows:
        try:
            await context.bot.send_message(chat_id=row["user_id"], text=END_TEXT)
        except TelegramError:
            pass
        await asyncio.sleep(0.05)  # 避免触发 Telegram 群发限流（~30 条/秒）
    await update.message.reply_text(f"✅ 已结束全部 {len(rows)} 个活跃对话。")


@owner_only
async def cmd_sessions(update: Update, context: ContextTypes.DEFAULT_TYPE):
    rows = get_active_sessions()
    if not rows:
        await update.message.reply_text("💤 当前没有活跃用户。")
        return
    current = get_reply_target()
    lines = [f"💬 <b>活跃会话（{len(rows)} 个）</b>", "━━━━━━━━━━━━━━━━━━"]
    for r in rows[:50]:
        marker = "  ◀ 当前回复目标" if r["user_id"] == current else ""
        lines.append(
            f"• <b>{who_row(r)}</b>{marker}\n"
            f"  🆔 <code>{ref(r['user_id'])}</code>  📨 {r['msg_count']} 条  🕐 {r['last_msg_at']}"
        )
    if len(rows) > 50:
        lines.append(f"… 另有 {len(rows) - 50} 个未显示")
    lines += ["━━━━━━━━━━━━━━━━━━", "回复转发消息，或 /r 用户ID 切换目标"]
    await update.message.reply_html("\n".join(lines))


@owner_only
async def cmd_r(update: Update, context: ContextTypes.DEFAULT_TYPE):
    if not context.args:
        current = get_reply_target()
        if current is None:
            await update.message.reply_text("❌ 尚未选定回复对象\n用法: /r 用户ID\n或直接回复某条转发消息")
            return
        await update.message.reply_html(
            "🎯 <b>当前回复目标</b>\n━━━━━━━━━━━━━━━━━━\n"
            f"👤 {who_uid(current)}\n🆔 <code>{ref(current)}</code>\n\n切换: /r 用户ID")
        return

    uid = resolve_uid(context.args[0])
    if uid is None:
        await update.message.reply_text("❌ 找不到该用户，用法: /r 用户ID")
        return
    set_reply_target(uid)
    status = "✅ 活跃中" if is_active(uid) else "⚠️ 无活跃会话（发消息将自动重开）"
    await update.message.reply_html(
        "🎯 <b>已切换回复目标</b>\n━━━━━━━━━━━━━━━━━━\n"
        f"👤 {who_uid(uid)}\n🆔 <code>{ref(uid)}</code>  {status}\n\n现在直接发消息即可发给 ta。")


@owner_only
async def cmd_block(update: Update, context: ContextTypes.DEFAULT_TYPE):
    uid = resolve_uid(context.args[0]) if context.args else None
    if uid is None:
        await update.message.reply_text("用法: /block 用户ID [原因]\n示例: /block 123456 广告骚扰")
        return
    if uid == OWNER_ID:
        await update.message.reply_text("❌ 不能拉黑自己。")
        return
    reason = " ".join(context.args[1:])
    block_user(uid, reason)
    clear_reply_target(only_if=uid)
    try:
        await context.bot.send_message(chat_id=uid, text="⛔ 你已被禁止使用此服务。")
    except TelegramError:
        pass
    await update.message.reply_html(
        "🚫 <b>已拉黑用户</b>\n━━━━━━━━━━━━━━━━━━\n"
        f"👤 {who_uid(uid)}\n🆔 <code>{ref(uid)}</code>"
        + (f"\n📝 原因: {esc(reason)}" if reason else "")
        + f"\n\n解除: /unblock {ref(uid)}")


@owner_only
async def cmd_unblock(update: Update, context: ContextTypes.DEFAULT_TYPE):
    uid = resolve_uid(context.args[0]) if context.args else None
    if uid is None:
        await update.message.reply_text("用法: /unblock 用户ID")
        return
    if not is_blocked(uid):
        await update.message.reply_html(f"⚠️ 用户 <code>{ref(uid)}</code> 不在黑名单中。")
        return
    unblock_user(uid)
    try:
        await context.bot.send_message(chat_id=uid, text="✅ 你已被解除限制，可以重新发送消息。")
    except TelegramError:
        pass
    await update.message.reply_html(f"✅ 已解除用户 <code>{ref(uid)}</code> 的拉黑。")


@owner_only
async def cmd_blocklist(update: Update, context: ContextTypes.DEFAULT_TYPE):
    rows = get_blocklist()
    if not rows:
        await update.message.reply_text("✅ 黑名单为空。")
        return
    lines = [f"🚫 <b>黑名单（{len(rows)} 人）</b>", "━━━━━━━━━━━━━━━━━━"]
    for r in rows[:50]:
        lines.append(
            f"• <b>{who(r['user_id'], r['first_name'], None, r['username'])}</b>\n"
            f"  🆔 <code>{ref(r['user_id'])}</code>  🕐 {r['blocked_at']}"
            + (f"\n  📝 {esc(r['reason'])}" if r["reason"] else ""))
    lines += ["━━━━━━━━━━━━━━━━━━", "解除: /unblock 用户ID"]
    await update.message.reply_html("\n".join(lines))

# ══════════════════════════════════════════════════════
#  消息转发核心
# ══════════════════════════════════════════════════════

async def handle_owner_message(update: Update, context: ContextTypes.DEFAULT_TYPE):
    msg = update.message
    via_reply = bool(msg.reply_to_message)

    if via_reply:
        target = lookup_user(msg.reply_to_message.message_id)
        if target is None:
            # 不再静默回落到“当前目标”，避免回错人
            await msg.reply_html(
                "⚠️ 这条被回复的消息无法关联到用户（不是转发消息，或已超过保留期）。\n"
                "请回复较新的转发消息，或用 /r 用户ID 指定目标。")
            return
        set_reply_target(target)
    else:
        target = get_reply_target()
        if target is None:
            await msg.reply_html("⚠️ <b>未选定回复对象</b>\n\n请<b>回复</b>某条转发消息，\n或用 /r 用户ID 指定目标。")
            return

    if is_blocked(target):
        await msg.reply_html(f"⛔ 该用户已被拉黑，无法发送。\n解除: /unblock {ref(target)}")
        return

    try:
        await context.bot.copy_message(chat_id=target, from_chat_id=OWNER_ID, message_id=msg.message_id)
    except Forbidden:
        await msg.reply_text("❌ 发送失败：对方已屏蔽机器人或停用了账号。")
        return
    except TelegramError as e:
        logger.warning("owner→user 失败 uid=%s err=%s", target, e)
        await msg.reply_text(f"❌ 发送失败：{e.message}")
        return

    open_session_for(target)
    _burst["uid"] = None  # 主人回复后，对方的下一条消息重新带头部卡片
    if via_reply:
        await ack(msg, "✓ 已发送")
    else:  # 靠 /r 指定目标发送：明确告知发给了谁，防止发错
        await msg.reply_html(f"→ 已发给 <b>{who_uid(target)}</b>")


async def relay_to_owner(bot, user, msg, *, show_header: bool, is_new: bool,
                         edited: bool, ids: list) -> None:
    """把用户消息送到主人。已发出的消息 id 实时追加进 ids，部分失败时也能回复。
    - 连发的后续消息：只复制内容（会提醒）
    - 文字：头部 + 正文合并为一个气泡，一次提醒
    - 媒体 / 超长文字：头部响提醒，内容静默，按钮挂在内容上
    """
    if not show_header:
        m = await bot.copy_message(chat_id=OWNER_ID, from_chat_id=msg.chat_id, message_id=msg.message_id)
        ids.append(m.message_id)
        return

    icon, _ = msg_kind(msg)
    header = build_header(user, icon, is_new, edited)
    kb = action_kb(user.id)
    no_preview = LinkPreviewOptions(is_disabled=True)

    if msg.text and len(msg.text) <= TEXT_CARD_LIMIT:
        m = await bot.send_message(
            chat_id=OWNER_ID, text=f"{header}\n{msg.text_html}",
            parse_mode=constants.ParseMode.HTML, reply_markup=kb, link_preview_options=no_preview)
        ids.append(m.message_id)
        return

    h = await bot.send_message(
        chat_id=OWNER_ID, text=header, parse_mode=constants.ParseMode.HTML,
        link_preview_options=no_preview)
    ids.append(h.message_id)
    c = await bot.copy_message(
        chat_id=OWNER_ID, from_chat_id=msg.chat_id, message_id=msg.message_id,
        reply_markup=kb, disable_notification=True)
    ids.append(c.message_id)


async def handle_user_message(update: Update, context: ContextTypes.DEFAULT_TYPE):
    user, msg = update.effective_user, update.message

    if is_blocked(user.id):
        return  # 对黑名单用户静默，避免被拿来刷屏

    verdict = rate_check(user.id)
    if verdict:
        if verdict == 1:
            await msg.reply_text("⏳ 发送太频繁了，请稍后再试。")
        return

    is_new = upsert_session(user, inc=1)
    show_header = is_new or need_header(user.id)

    ids: list = []
    try:
        await relay_to_owner(context.bot, user, msg, show_header=show_header,
                             is_new=is_new, edited=False, ids=ids)
        mark_burst(user.id)
    except TelegramError as e:
        logger.error("转发给主人失败 uid=%s err=%s", user.id, e)
        await msg.reply_text("❌ 消息发送失败，请稍后重试。")
        return
    finally:
        save_msg_map(ids, user.id)

    await ack(msg, "✅ 消息已发送，等待回复…")


async def handle_edited_message(update: Update, context: ContextTypes.DEFAULT_TYPE):
    """用户编辑了已发送的消息：给主人发一张“已编辑”卡片（含新内容）。"""
    msg, user = update.edited_message, update.effective_user
    if msg is None or user is None or user.id == OWNER_ID:
        return
    if is_blocked(user.id) or rate_check(user.id):
        return

    ids: list = []
    try:
        await relay_to_owner(context.bot, user, msg, show_header=True,
                             is_new=False, edited=True, ids=ids)
        mark_burst(user.id)
    except TelegramError as e:
        logger.error("转发编辑消息失败 uid=%s err=%s", user.id, e)
    finally:
        save_msg_map(ids, user.id)


async def handle_message(update: Update, context: ContextTypes.DEFAULT_TYPE):
    if update.message is None or update.effective_user is None:
        return
    if update.effective_user.id == OWNER_ID:
        await handle_owner_message(update, context)
    else:
        await handle_user_message(update, context)

# ══════════════════════════════════════════════════════
#  按钮回调
# ══════════════════════════════════════════════════════

async def callback_handler(update: Update, context: ContextTypes.DEFAULT_TYPE):
    q = update.callback_query
    if q.from_user.id != OWNER_ID:
        await q.answer("❌ 无权操作", show_alert=True)  # 每个 query 只能 answer 一次
        return

    action, _, raw = (q.data or "").partition(":")
    if not raw.isdigit():
        await q.answer()
        return
    uid = int(raw)

    async def swap_markup(blocked: bool):
        try:
            await q.edit_message_reply_markup(reply_markup=action_kb(uid, blocked))
        except BadRequest:
            pass  # message is not modified 等，忽略

    if action == "target":
        set_reply_target(uid)
        await q.answer(f"🎯 回复目标: {who_uid(uid).replace('&amp;', '&')}"[:190])
    elif action == "block":
        block_user(uid)
        clear_reply_target(only_if=uid)
        try:
            await context.bot.send_message(chat_id=uid, text="⛔ 你已被禁止使用此服务。")
        except TelegramError:
            pass
        await q.answer("🚫 已拉黑")
        await swap_markup(True)
    elif action == "end":
        was_active = is_active(uid)
        close_session(uid)
        clear_reply_target(only_if=uid)
        if was_active:
            try:
                await context.bot.send_message(chat_id=uid, text=END_TEXT)
            except TelegramError:
                pass
        await q.answer("📴 已结束对话" if was_active else "该对话已经结束")
    elif action == "unblock":
        if is_blocked(uid):
            unblock_user(uid)
            try:
                await context.bot.send_message(chat_id=uid, text="✅ 你已被解除限制，可以重新发送消息。")
            except TelegramError:
                pass
        await q.answer("✅ 已解除拉黑")
        await swap_markup(False)
    else:
        await q.answer()

# ══════════════════════════════════════════════════════
#  定时维护 / 错误处理 / 入口
# ══════════════════════════════════════════════════════

async def housekeeping(context: ContextTypes.DEFAULT_TYPE):
    n = purge_msg_map()
    now = time.monotonic()
    for uid in [u for u, q in _hits.items() if not q or now - q[-1] > RATE_WINDOW]:
        _hits.pop(uid, None)
    logger.info("定时维护：清理过期消息映射 %d 条", n)


async def on_error(update, context: ContextTypes.DEFAULT_TYPE):
    logger.error("未处理的异常", exc_info=context.error)


async def post_init(app: Application):
    try:
        await app.bot.set_my_commands([
            BotCommand("start", "开始"), BotCommand("help", "帮助"), BotCommand("end", "结束对话")])
        await app.bot.set_my_commands(
            [BotCommand("sessions", "活跃会话"), BotCommand("r", "查看/切换回复目标"),
             BotCommand("end", "结束对话"), BotCommand("endall", "结束全部对话"),
             BotCommand("block", "拉黑"), BotCommand("unblock", "解除拉黑"),
             BotCommand("blocklist", "黑名单"), BotCommand("help", "帮助")],
            scope=BotCommandScopeChat(OWNER_ID))
    except TelegramError as e:
        logger.warning("设置命令菜单失败: %s", e)


def main():
    init_db()
    purge_msg_map()
    app = Application.builder().token(BOT_TOKEN).post_init(post_init).build()

    private = filters.ChatType.PRIVATE  # 只处理私聊，防止被拉进群后转发群消息
    for name, handler in [
        ("start", cmd_start), ("help", cmd_help), ("end", cmd_end), ("endall", cmd_endall),
        ("sessions", cmd_sessions), ("r", cmd_r), ("block", cmd_block),
        ("unblock", cmd_unblock), ("blocklist", cmd_blocklist),
    ]:
        app.add_handler(CommandHandler(name, handler, filters=private))

    app.add_handler(CallbackQueryHandler(callback_handler))
    app.add_handler(MessageHandler(
        private & filters.UpdateType.MESSAGE & ~filters.COMMAND & ~filters.StatusUpdate.ALL,
        handle_message))
    app.add_handler(MessageHandler(
        private & filters.UpdateType.EDITED_MESSAGE & ~filters.COMMAND,
        handle_edited_message))
    app.add_error_handler(on_error)

    if app.job_queue:
        app.job_queue.run_repeating(housekeeping, interval=6 * 3600, first=60)
    else:
        logger.warning("JobQueue 不可用，已跳过定时清理（仅启动时清理一次）")

    logger.info("🤖 机器人启动 | 主人ID=%s | 匿名=%s", OWNER_ID, ANONYMOUS_MODE)
    app.run_polling(allowed_updates=["message", "edited_message", "callback_query"])


if __name__ == "__main__":
    main()
BOTEOF

    chmod 644 "$INSTALL_DIR/bot.py" "$INSTALL_DIR/requirements.txt"
    success "程序文件写入完成"
}

# ─────────────────────────── 安装流程 ───────────────────────────

setup_venv() {
    step "准备 Python 虚拟环境"
    local venv="${INSTALL_DIR}/venv"
    if [[ ! -x "$venv/bin/python" ]] || ! py_ok "$venv/bin/python"; then
        rm -rf "$venv"
        "$PYTHON_CMD" -m venv "$venv" \
            || error "创建虚拟环境失败，请确认已安装 python3-venv（Debian/Ubuntu）。"
    fi
    "$venv/bin/pip" install -q --disable-pip-version-check --no-cache-dir -U pip
    "$venv/bin/pip" install -q --disable-pip-version-check --no-cache-dir \
        -r "${INSTALL_DIR}/requirements.txt" \
        || error "依赖安装失败，请检查服务器能否访问 pypi.org"
    success "依赖安装完成 (python-telegram-bot ${PTB_VERSION})"
}

create_service() {
    step "创建 systemd 服务"
    cat > "/etc/systemd/system/${SERVICE_NAME}.service" << EOF
[Unit]
Description=Telegram Relay Chat Bot v3
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
WorkingDirectory=${INSTALL_DIR}
EnvironmentFile=${ENV_FILE}
Environment=PYTHONUNBUFFERED=1
Environment=PYTHONDONTWRITEBYTECODE=1
ExecStart=${INSTALL_DIR}/venv/bin/python ${INSTALL_DIR}/bot.py
Restart=always
RestartSec=5

# 安全加固：非 root 运行，仅数据目录可写
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
PrivateDevices=true
ProtectKernelTunables=true
ProtectControlGroups=true
RestrictSUIDSGID=true
ReadWritePaths=${DATA_DIR}

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
    success "服务已创建: ${SERVICE_NAME}（用户 ${SERVICE_USER}）"
}

create_manage_script() {
    cat > /usr/local/bin/tgbot << EOF
#!/usr/bin/env bash
SVC="${SERVICE_NAME}"; DIR="${INSTALL_DIR}"; ENV="${ENV_FILE}"; SUSER="${SERVICE_USER}"
EOF
    cat >> /usr/local/bin/tgbot << 'EOF'
[[ $EUID -eq 0 ]] || exec sudo "$0" "$@"

case "${1:-}" in
    start|stop|restart) systemctl "$1" "$SVC" && echo "✅ $1 完成" ;;
    status)  systemctl status "$SVC" --no-pager ;;
    log)     journalctl -u "$SVC" -n 100 -f ;;
    edit)    ${EDITOR:-vi} "$ENV" && systemctl restart "$SVC" && echo "🔄 配置已生效（已重启）" ;;
    backup)
        out="${2:-/root/tgbot-backup-$(date +%Y%m%d-%H%M%S).db}"
        "$DIR/venv/bin/python" - "$DIR/data/chat.db" "$out" << 'PY'
import sqlite3, sys
src = sqlite3.connect(sys.argv[1]); dst = sqlite3.connect(sys.argv[2])
with dst:
    src.backup(dst)
PY
        chmod 600 "$out" && echo "✅ 数据库已备份到 $out" ;;
    uninstall)
        read -rp "确认卸载并删除全部数据（会话/黑名单）? [y/N]: " yn
        [[ "$yn" =~ ^[Yy]$ ]] || { echo "已取消"; exit 0; }
        systemctl stop "$SVC" 2>/dev/null
        systemctl disable "$SVC" 2>/dev/null
        rm -f "/etc/systemd/system/${SVC}.service" "$ENV" /usr/local/bin/tgbot
        rm -rf "$DIR"
        id -u "$SUSER" >/dev/null 2>&1 && userdel "$SUSER" 2>/dev/null
        systemctl daemon-reload
        echo "✅ 已卸载" ;;
    *) echo "用法: tgbot {start|stop|restart|status|log|edit|backup [路径]|uninstall}" ;;
esac
EOF
    chmod +x /usr/local/bin/tgbot
    success "管理脚本已安装: tgbot"
}

start_bot() {
    step "启动机器人"
    systemctl restart "$SERVICE_NAME"
    sleep 3
    if systemctl is-active --quiet "$SERVICE_NAME"; then
        success "机器人启动成功！"
    else
        warn "启动失败，最近日志如下："
        journalctl -u "$SERVICE_NAME" -n 20 --no-pager || true
        warn "常见原因：Token 错误 / 同一 Token 在别处运行（Conflict）/ 网络无法访问 Telegram"
    fi
}

print_summary() {
    local mode="实名"; [[ "$ANONYMOUS_MODE" == "true" ]] && mode="匿名"
    echo ""
    echo -e "${GREEN}${BOLD}╔════════════════════════════════════════════════════╗${NC}"
    echo -e "${GREEN}${BOLD}║       🎉  安装完成！客服中转机器人 v3 已就绪        ║${NC}"
    echo -e "${GREEN}${BOLD}╚════════════════════════════════════════════════════╝${NC}"
    echo ""
    echo -e "  ${BOLD}安装目录:${NC}   ${INSTALL_DIR}"
    echo -e "  ${BOLD}配置文件:${NC}   ${ENV_FILE}  (600)"
    echo -e "  ${BOLD}数据库:${NC}     ${DATA_DIR}/chat.db"
    echo -e "  ${BOLD}主人 ID:${NC}    ${OWNER_ID}"
    echo -e "  ${BOLD}模式:${NC}       ${mode}"
    echo ""
    echo -e "  ${BOLD}── 服务器管理 ──────────────────────────────${NC}"
    echo -e "    ${CYAN}tgbot start|stop|restart${NC}   启停/重启"
    echo -e "    ${CYAN}tgbot status${NC}               运行状态"
    echo -e "    ${CYAN}tgbot log${NC}                  实时日志"
    echo -e "    ${CYAN}tgbot edit${NC}                 编辑配置并自动重启"
    echo -e "    ${CYAN}tgbot backup${NC}               备份数据库"
    echo -e "    ${CYAN}tgbot uninstall${NC}            卸载"
    echo ""
    echo -e "  ${BOLD}── 主人 Telegram 用法 ──────────────────────${NC}"
    echo -e "    ${CYAN}回复转发消息${NC}               自动回复对应用户（推荐）"
    echo -e "    ${CYAN}/r 用户ID${NC}                  手动切换回复目标"
    echo -e "    ${CYAN}/sessions /end /endall${NC}     会话管理"
    echo -e "    ${CYAN}/block /unblock /blocklist${NC} 黑名单"
    echo ""
    echo -e "  ${GREEN}${BOLD}➜ 去 Telegram 找你的机器人${BOT_USERNAME:+ (@${BOT_USERNAME})}，发 /start 开始！${NC}"
    echo ""
}

# ─────────────────────────── 主流程 ───────────────────────────

main() {
    banner
    preflight
    install_deps
    collect_config
    write_env
    write_files
    setup_venv
    create_service
    create_manage_script
    start_bot
    print_summary
}

main "$@"
