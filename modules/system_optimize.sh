#!/bin/bash
# 系统信息与优化模块

if [ -z "$VPS_COMMON_LOADED" ]; then
    source /usr/local/share/vn_modules/common.sh 2>/dev/null || {
        echo "无法加载公共函数库"
        exit 1
    }
fi
detect_os
check_dependencies
check_root

CLI_MODE=0
ASSUME_YES=0

pause() { [ "$CLI_MODE" = 1 ] || read -rp "$1" dummy; }
cls() { [ "$CLI_MODE" = 1 ] || clear; }
# CLI 下：带 -y 直接同意；无终端且没带 -y 则视为拒绝
ask() {
    [ "$ASSUME_YES" = 1 ] && return 0
    [ "$CLI_MODE" = 1 ] && [ ! -t 0 ] && return 1
    confirm_action "$@"
}

# 返回值：0 需要重启，1 不需要，2 无法判断
reboot_needed() {
    [ -f /var/run/reboot-required ] && return 0
    if command -v apt-get &>/dev/null; then
        # 只比较同一类型的内核（如 cloud-amd64 与 amd64 不混比）
        local running flavor latest
        running=$(uname -r)
        flavor=$(echo "$running" | sed -E 's/^[0-9.]+(\+[^-]+)?(-[0-9]+)?-//')
        latest=$(for f in "${BOOT_DIR:-/boot}"/vmlinuz-*; do
                     [ -e "$f" ] || continue
                     v=${f##*/vmlinuz-}
                     [ "$(echo "$v" | sed -E 's/^[0-9.]+(\+[^-]+)?(-[0-9]+)?-//')" = "$flavor" ] && echo "$v"
                 done | sort -V | tail -1)
        [ -z "$latest" ] && return 2
        [ "$(printf '%s\n' "$running" "$latest" | sort -V | tail -1)" != "$running" ] && return 0
        return 1
    fi
    command -v needs-restarting &>/dev/null || return 2
    needs-restarting -r &>/dev/null
    case $? in 0) return 1 ;; 1) return 0 ;; *) return 2 ;; esac
}

show_reboot_status() {
    reboot_needed
    case $? in
        0) printf "${RED}需要重启：有更新尚未生效。${NC}\n" ;;
        1) printf "${GREEN}无需重启。${NC}\n" ;;
        *) printf "${YELLOW}无法判断是否需要重启（容器环境，或缺少 needs-restarting）。${NC}\n" ;;
    esac
}

check_time_sync() {
    cls
    printf "${BLUE}===== 时间同步检查 =====${NC}\n"
    if ! command -v timedatectl &>/dev/null; then
        printf "${RED}没有 timedatectl，无法检查。${NC}\n"
        pause "按回车键返回..."
        return 1
    fi
    local synced rc=0
    synced=$(timedatectl show -p NTPSynchronized --value 2>/dev/null)
    printf "当前时间 : %s\n" "$(date '+%F %T %Z')"
    printf "时区     : %s\n" "$(timedatectl show -p Timezone --value 2>/dev/null)"
    if [ "$synced" = "yes" ]; then
        printf "${GREEN}✔ 时间已同步。${NC}\n"
    else
        rc=1
        printf "${RED}✘ 时间未同步。${NC}\n"
        if [ "$CLI_MODE" = 0 ] && ask "是否开启 NTP 同步？"; then
            if timedatectl set-ntp true; then
                printf "已开启，同步可能需要几十秒，请稍后再查。\n"
            else
                printf "${RED}开启失败。请检查是否安装了 systemd-timesyncd 或 chrony；容器内时间由宿主机控制。${NC}\n"
            fi
        fi
    fi
    pause "按回车键继续..."
    return $rc
}

show_system_info() {
    cls
    printf "${BLUE}========== 系统信息 ==========${NC}\n"
    printf "主机名       : %s\n" "$(hostname)"
    printf "操作系统     : %s\n" "$(cat /etc/os-release | grep PRETTY_NAME | cut -d= -f2 | tr -d '"')"
    printf "内核版本     : %s\n" "$(uname -r)"
    printf "运行时间     : %s  启动于 %s\n" "$(LC_ALL=C uptime -p)" "$(LC_ALL=C uptime -s)"
    printf "当前用户数   : %s\n" "$(who | wc -l)"
    printf "时间同步     : %s\n" "$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo '未知')"
    printf "重启状态     : "; show_reboot_status
    echo ""

    # CPU
    printf "${YELLOW}--- CPU ---${NC}\n"
    printf "型号         : %s\n" "$(LC_ALL=C lscpu | grep '^Model name' | cut -d: -f2 | xargs)"
    local sockets cores_per_socket total_cores
    sockets=$(LC_ALL=C lscpu | grep '^Socket(s):' | awk '{print $2}')
    cores_per_socket=$(LC_ALL=C lscpu | grep -E '^Core\(s\) per socket' | awk '{print $4}')
    if [[ "$sockets" =~ ^[0-9]+$ && "$cores_per_socket" =~ ^[0-9]+$ ]]; then
        total_cores=$(( sockets * cores_per_socket ))
    else
        # lscpu 字段缺失时退化为逻辑核心数（多数 VPS 场景下二者本就相等）
        total_cores=$(nproc)
    fi
    printf "核心/线程    : %s 核 / %s 线程\n" "$total_cores" "$(nproc)"
    # 1 秒采样计算 CPU 使用率（含 iowait/irq/softirq/steal；iowait 计为空闲）
    local u1 n1 s1 i1 w1 q1 sq1 st1 u2 n2 s2 i2 w2 q2 sq2 st2 cpu_diff cpu_idle_diff cpu_usage=0
    read -r _ u1 n1 s1 i1 w1 q1 sq1 st1 _ < /proc/stat
    sleep 1
    read -r _ u2 n2 s2 i2 w2 q2 sq2 st2 _ < /proc/stat
    cpu_diff=$(( u2+n2+s2+i2+w2+q2+sq2+st2 - (u1+n1+s1+i1+w1+q1+sq1+st1) ))
    cpu_idle_diff=$(( i2+w2 - (i1+w1) ))
    [ "$cpu_diff" -gt 0 ] && cpu_usage=$(( (cpu_diff - cpu_idle_diff) * 100 / cpu_diff ))
    printf "CPU 使用率   : %s%%\n" "$cpu_usage"
    # 负载
    printf "平均负载     : %s\n" "$(LC_ALL=C uptime | awk -F'load average:' '{print $2}' | sed 's/,//g')"
    echo ""

    # 内存
    printf "${YELLOW}--- 内存 ---${NC}\n"
    mem_total=$(free -m | awk 'NR==2{print $2}')
    mem_used=$(free -m | awk 'NR==2{print $3}')
    mem_pct=$(( mem_used * 100 / mem_total ))
    printf "内存使用     : %dMB / %dMB (%d%%)\n" "$mem_used" "$mem_total" "$mem_pct"
    # 显示缓存/可用
    mem_buff=$(free -m | awk 'NR==2{print $6}')
    printf "缓冲/缓存    : %dMB\n" "$mem_buff"
    # Swap
    swap_total=$(free -m | awk 'NR==3{print $2}')
    swap_used=$(free -m | awk 'NR==3{print $3}')
    if [ "$swap_total" -gt 0 ]; then
        swap_pct=$(( swap_used * 100 / swap_total ))
        printf "Swap 使用    : %dMB / %dMB (%d%%)\n" "$swap_used" "$swap_total" "$swap_pct"
    else
        printf "Swap         : 未启用\n"
    fi
    echo ""

    # 磁盘
    printf "${YELLOW}--- 磁盘使用 ---${NC}\n"
    df -h --type=ext4 --type=xfs --type=btrfs --type=ext3 --type=zfs 2>/dev/null || df -h | grep -vE '^(tmpfs|devtmpfs|efivarfs|overlay|none)'
    echo ""

    # 进程
    printf "${YELLOW}--- 进程 ---${NC}\n"
    printf "进程总数     : %s\n" "$(ps aux --no-headers 2>/dev/null | wc -l)"
    zombies=$(ps -eo stat= 2>/dev/null | grep -c '^Z' || true)
    printf "僵尸进程     : %s\n" "$zombies"
    echo ""

    # 网络配置
    printf "${BLUE}========== 网络信息 ==========${NC}\n"
    echo "=== 网卡地址 ==="
    ip -br addr | awk '$1!="lo"' 
    echo ""
    echo "=== 默认网关 ==="
    ip route | grep default
    echo ""
    echo "=== DNS 服务器 ==="
    cat /etc/resolv.conf | grep nameserver
    echo ""

    # 公网 IPv4 (可能耗时，主源失败/超时时换备用源重试一次)
    printf "${YELLOW}--- 公网 IP ---${NC}\n"
    pub_ip=$(curl -s4 --max-time 3 https://ifconfig.me 2>/dev/null)
    [ -z "$pub_ip" ] && pub_ip=$(curl -s4 --max-time 3 https://ip.sb 2>/dev/null)
    printf "IPv4         : %s\n" "${pub_ip:-无法获取}"
    # IPv6
    pub_ip6=""
    if ip -6 addr show scope global 2>/dev/null | grep -q inet6; then
        pub_ip6=$(curl -s6 --max-time 3 https://ifconfig.me 2>/dev/null)
        [ -z "$pub_ip6" ] && pub_ip6=$(curl -s6 --max-time 3 https://ip.sb 2>/dev/null)
    fi
    printf "IPv6         : %s\n" "${pub_ip6:-无或超时}"
    echo ""

    # 网络流量 (需要 vnstat)
    if command -v vnstat &>/dev/null; then
        iface=$(ip route | grep default | awk '{print $5}' | head -n1)
        if [ -n "$iface" ]; then
            printf "${YELLOW}--- 网络流量 (%s) ---${NC}\n" "$iface"
            vnstat -i "$iface" -d | tail -3
        fi
    fi

    echo ""
    pause "按回车键继续..."
}

install_bbr() {
    cls
    printf "${BLUE}===== BBR 加速状态与设置 =====${NC}\n"
    local kernel_full kernel_ver
    kernel_full=$(uname -r)
    kernel_ver=$(echo "$kernel_full" | cut -d. -f1-2)
    printf "当前内核版本: %s\n" "$kernel_full"

    local current_cc
    current_cc=$(sysctl net.ipv4.tcp_congestion_control 2>/dev/null | awk '{print $3}')
    printf "当前拥塞控制算法: %s\n" "${current_cc:-未知}"
    printf "当前队列算法: %s\n" "$(sysctl -n net.core.default_qdisc 2>/dev/null || echo '未知')"

    if [ "$current_cc" = "bbr" ]; then
        printf "${GREEN}BBR 已启用！${NC}\n"
        pause "按回车键返回..."
        return
    fi

    if [ "$(printf '%s\n' "$kernel_ver" "4.9" | sort -V | head -1)" != "4.9" ]; then
        printf "${RED}内核版本过低（当前 %s，需要 >= 4.9），不支持 BBR。${NC}\n" "$kernel_ver"
        pause "按回车键返回..."
        return 1
    fi

    if [ "$CLI_MODE" = 0 ] && ! confirm_action "BBR 未启用，是否立即开启？" "Y"; then
        return
    fi

    local bbr_conf="/etc/sysctl.d/99-bbr.conf"

    local old_qdisc
    old_qdisc=$(sysctl -n net.core.default_qdisc 2>/dev/null)

    # 写入 drop-in 文件：Debian 13 及其他发行版开机均会读取 /etc/sysctl.d/*.conf
    mkdir -p /etc/sysctl.d
    cat > "$bbr_conf" <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF

    # 确保 bbr 模块已加载，并设置开机自动加载
    modprobe tcp_bbr 2>/dev/null
    if [ -d /etc/modules-load.d ]; then
        echo "tcp_bbr" > /etc/modules-load.d/bbr.conf
    fi

    # 只应用自己的文件，不受其他配置文件中错误行的影响
    sysctl -p "$bbr_conf" &>/dev/null
    local new_cc
    new_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    if [ "$new_cc" = "bbr" ]; then
        # 确认生效后再清理 /etc/sysctl.conf 中的旧配置，避免重复/冲突
        if [ -f /etc/sysctl.conf ]; then
            sed -i -e '/^[[:space:]]*net\.core\.default_qdisc/d' \
                   -e '/^[[:space:]]*net\.ipv4\.tcp_congestion_control/d' /etc/sysctl.conf
        fi
        printf "${GREEN}BBR 加速已激活！${NC}\n"
        printf "新拥塞控制算法: %s\n" "$new_cc"
        printf "新队列算法: %s\n" "$(sysctl -n net.core.default_qdisc 2>/dev/null)"
        printf "配置已持久化到: %s\n" "$bbr_conf"
    else
        rm -f "$bbr_conf" /etc/modules-load.d/bbr.conf
        # 恢复运行中的参数
        [ -n "$old_qdisc" ] && sysctl -w net.core.default_qdisc="$old_qdisc" &>/dev/null
        [ -n "$current_cc" ] && sysctl -w net.ipv4.tcp_congestion_control="$current_cc" &>/dev/null
        printf "${RED}BBR 启用失败（当前算法: %s），已回滚配置。请检查内核是否包含 tcp_bbr 模块（LXC/OpenVZ 容器通常不支持）。${NC}\n" "${new_cc:-未知}"
    fi
    pause "按回车键继续..."
    [ "$new_cc" = "bbr" ]
}

config_swap() {
    cls
    printf "${BLUE}当前 Swap 状态：${NC}\n"
    swapon --show
    echo ""
    local swap_size="${1:-}" ok=0
    [ -n "$swap_size" ] || read -rp "输入要创建的 Swap 大小 (MB) [例如 1024]，输入 0 取消: " swap_size
    [ -z "$swap_size" ] && return
    if ! [[ $swap_size =~ ^[0-9]+$ ]]; then
        printf "${RED}输入的不是有效数字${NC}\n"
        pause "按回车键继续..."
        return 1
    fi
    swap_size=$((10#$swap_size))
    [ "$swap_size" -eq 0 ] && return

    # 检查磁盘空间，根分区至少预留 512MB
    local avail_mb old_mb=0 reserve_mb=512 remove_first=0
    rm -f /swapfile.new
    avail_mb=$(df -Pm / | awk 'NR==2{print $4}')
    [ -f /swapfile ] && old_mb=$(( $(stat -c %s /swapfile) / 1024 / 1024 ))
    if [ $(( swap_size + reserve_mb )) -gt $(( avail_mb + old_mb )) ]; then
        printf "${RED}✘ 磁盘空间不足：需要 %sMB（另预留 %sMB），可用约 %sMB。${NC}\n" \
            "$swap_size" "$reserve_mb" "$(( avail_mb + old_mb ))"
        pause "按回车键继续..."
        return 1
    fi
    if [ $(( swap_size + reserve_mb )) -gt "$avail_mb" ]; then
        printf "${YELLOW}空间不足以同时保留新旧 swap，需要先删除现有 /swapfile。若之后创建失败，旧 swap 无法恢复。${NC}\n"
        ask "是否继续？" || return 1
        remove_first=1
    fi

    local was_active=0
    swapon --show=NAME --noheadings 2>/dev/null | grep -qx "/swapfile" && was_active=1

    if [ "$remove_first" -eq 1 ]; then
        if [ "$was_active" -eq 1 ] && ! swapoff /swapfile; then
            printf "${RED}✘ 关闭现有 swap 失败（可能内存不足），已中止。${NC}\n"
            pause "按回车键继续..."
            return 1
        fi
        was_active=0
        rm -f /swapfile
    fi

    printf "${YELLOW}正在创建 swap 文件...${NC}\n"
    if ! ( umask 077; dd if=/dev/zero of=/swapfile.new bs=1M count="$swap_size" status=progress \
            && mkswap /swapfile.new >/dev/null ); then
        rm -f /swapfile.new
        printf "${RED}✘ Swap 文件创建失败。${NC}\n"
    elif [ "$was_active" -eq 1 ] && ! swapoff /swapfile; then
        rm -f /swapfile.new
        printf "${RED}✘ 关闭现有 swap 失败（可能内存不足），原 swap 保持不变。${NC}\n"
    else
        [ -f /swapfile ] && mv -f /swapfile /swapfile.old
        if mv -f /swapfile.new /swapfile && swapon /swapfile; then
            rm -f /swapfile.old
            ok=1
            printf "${GREEN}✔ Swap 创建成功，大小 %sMB${NC}\n" "$swap_size"
        else
            rm -f /swapfile /swapfile.new
            printf "${RED}✘ 启用失败，请检查文件系统是否支持（如 btrfs/zfs）。${NC}\n"
            if [ -f /swapfile.old ]; then
                mv -f /swapfile.old /swapfile
                [ "$was_active" -eq 1 ] && swapon /swapfile && printf "${YELLOW}已恢复原 swap。${NC}\n"
            fi
        fi
    fi

    # 让 /etc/fstab 与实际文件保持一致
    if [ -f /swapfile ]; then
        if swapon --show=NAME --noheadings 2>/dev/null | grep -qx "/swapfile" \
            && ! grep -qE '^[[:space:]]*/swapfile[[:space:]]' /etc/fstab; then
            # 原文件末尾没有换行时先补一个，避免与最后一行粘在一起
            [ -n "$(tail -c1 /etc/fstab 2>/dev/null)" ] && echo >> /etc/fstab
            echo "/swapfile none swap sw 0 0" >> /etc/fstab
        fi
    else
        sed -i '/^[[:space:]]*\/swapfile[[:space:]]/d' /etc/fstab
    fi
    pause "按回车键继续..."
    [ "$ok" = 1 ]
}

# 输入 apt list --upgradable 的行，输出含安全修复的包名。
# 不能只看候选版本的来源：安全修复之后 -updates 可能发布了更高版本。
list_security_pkgs() {
    local line name arch old ver
    while read -r line; do
        [[ $line =~ ^([^/]+)/[^\ ]+\ [^\ ]+\ ([^\ ]+)\ \[upgradable\ from:\ ([^]]+)\] ]] || continue
        name=${BASH_REMATCH[1]} arch=${BASH_REMATCH[2]} old=${BASH_REMATCH[3]}
        [ "$arch" = all ] || name="$name:$arch"
        while read -r ver; do
            if dpkg --compare-versions "$ver" gt "$old"; then
                echo "$name"
                break
            fi
        done < <(apt-cache madison "$name" 2>/dev/null \
                 | awk -F'|' '$3 ~ /-security\/|debian-security/ {gsub(/ /, "", $2); print $2}')
    done
}

check_security_updates() {
    cls
    printf "${BLUE}===== 安全更新检查 =====${NC}\n"

    local check_only="${1:-0}" rc_out=0
    local os_family=""
    if command -v apt-get &>/dev/null; then
        os_family="debian"
    elif command -v dnf &>/dev/null; then
        os_family="dnf"
    elif command -v yum &>/dev/null; then
        os_family="yum"
    else
        printf "${RED}未识别的包管理器，无法检查更新。${NC}\n"
        pause "按回车键返回..."
        return 1
    fi

    case "$os_family" in
        debian)
            printf "${YELLOW}正在刷新软件源...${NC}\n"
            local apt_err
            apt_err=$(apt-get update -qq -o APT::Update::Error-Mode=any 2>&1)
            if [ $? -ne 0 ]; then
                printf "${RED}软件源刷新失败：${NC}\n%s\n" "$apt_err"
                pause "按回车键返回..."
                return 1
            fi

            # 没有配置安全源时，结果为 0 没有意义
            if ! apt-cache policy 2>/dev/null | grep -qE -- '-security|debian-security'; then
                printf "${RED}✘ 未检测到安全更新源，无法判断。请检查 /etc/apt/sources.list 和 sources.list.d/。${NC}\n"
                pause "按回车键返回..."
                return 1
            fi

            local upgrade_list upgradable_all upgradable_sec sec_list
            if ! upgrade_list=$(LC_ALL=C apt list --upgradable 2>/dev/null); then
                printf "${RED}获取可升级列表失败。${NC}\n"
                pause "按回车键返回..."
                return 1
            fi
            upgrade_list=$(echo "$upgrade_list" | grep '^[^ ]*/')
            upgradable_all=$(echo "$upgrade_list" | grep -c . || true)
            sec_list=$(echo "$upgrade_list" | list_security_pkgs)
            upgradable_sec=$(echo "$sec_list" | grep -c . || true)

            printf "可升级软件包总数 : %s\n" "$upgradable_all"
            printf "${YELLOW}其中安全更新     : %s${NC}\n" "$upgradable_sec"

            if [ "$upgradable_sec" -eq 0 ]; then
                printf "${GREEN}✔ 没有待安装的安全更新。${NC}\n"
                show_reboot_status
                pause "按回车键返回..."
                return
            fi

            echo ""
            printf "${YELLOW}安全更新列表：${NC}\n"
            echo "$sec_list" | sed 's/^/  - /'
            echo ""

            if [ "$check_only" = 1 ]; then
                rc_out=100
            elif ask "是否立即安装安全更新？"; then
                local sec_pkgs
                sec_pkgs="$sec_list"
                if [ -n "$sec_pkgs" ]; then
                    # shellcheck disable=SC2086
                    local auto_pkgs
                    auto_pkgs=$(apt-mark showauto $sec_pkgs)
                    if DEBIAN_FRONTEND=noninteractive apt-get install --only-upgrade -y --no-remove \
                        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold $sec_pkgs; then
                        printf "${GREEN}✔ 安全更新安装完成。${NC}\n"
                    else
                        rc_out=1
                        printf "${RED}✘ 安全更新安装过程中出现错误，请检查日志。${NC}\n"
                    fi
                    # 还原“自动安装”标记
                    [ -n "$auto_pkgs" ] && apt-mark auto $auto_pkgs >/dev/null
                else
                    rc_out=1
                    printf "${RED}未能获取安全更新包列表。${NC}\n"
                fi
            else
                rc_out=100
            fi
            ;;
        dnf|yum)
            local pm="$os_family"
            if [ "$pm" = "yum" ] && ! rpm -q --whatprovides yum-plugin-security &>/dev/null; then
                printf "${YELLOW}提示: 未检测到 yum-plugin-security 插件，安全更新识别可能不准确。${NC}\n"
                printf "${YELLOW}建议先执行: yum install -y yum-plugin-security${NC}\n\n"
            fi

            printf "${YELLOW}正在检查更新...${NC}\n"
            local raw rc sec_output sec_count
            # check-update 退出码：0 无更新，100 有更新，其他为出错
            raw=$($pm -q check-update --security 2>&1)
            rc=$?
            if [ "$rc" -ne 0 ] && [ "$rc" -ne 100 ]; then
                printf "${RED}检查更新失败（退出码 %s）：${NC}\n%s\n" "$rc" "$raw"
                pause "按回车键返回..."
                return 1
            fi
            sec_output=$(echo "$raw" | awk '/^Obsoleting/ {exit} NF==3 && $1 ~ /\.[A-Za-z0-9_]+$/')
            sec_count=$(echo "$sec_output" | grep -c . || true)
            [ -z "$sec_output" ] && sec_count=0

            if [ "$sec_count" -eq 0 ]; then
                if is_centos; then
                    printf "${YELLOW}无法判断：CentOS 源通常不含安全公告信息，请查看全部可升级软件包。${NC}\n"
                    pause "按回车键返回..."
                    return 1
                fi
                printf "${GREEN}✔ 没有待安装的安全更新（或当前包管理器不支持安全更新过滤）。${NC}\n"
                show_reboot_status
                pause "按回车键返回..."
                return
            fi

            printf "${YELLOW}安全更新数量: %s${NC}\n" "$sec_count"
            echo "$sec_output"
            echo ""

            if [ "$check_only" = 1 ]; then
                rc_out=100
            elif ask "是否立即安装安全更新？"; then
                if $pm update --security -y; then
                    printf "${GREEN}✔ 安全更新安装完成。${NC}\n"
                else
                    rc_out=1
                        printf "${RED}✘ 安全更新安装过程中出现错误，请检查日志。${NC}\n"
                fi
            else
                rc_out=100
            fi
            ;;
    esac

    show_reboot_status
    pause "按回车键继续..."
    return $rc_out
}

auto_update_enabled() {
    if command -v apt-get &>/dev/null; then
        apt-config dump APT::Periodic::Unattended-Upgrade 2>/dev/null | grep -q '"1"' \
            && command -v unattended-upgrade &>/dev/null \
            && systemctl is-enabled --quiet apt-daily.timer 2>/dev/null \
            && systemctl is-enabled --quiet apt-daily-upgrade.timer 2>/dev/null
    else
        systemctl is-enabled --quiet dnf-automatic.timer 2>/dev/null \
            && grep -qE '^[[:space:]]*apply_updates[[:space:]]*=[[:space:]]*yes' "${DNF_AUTO_CONF:-/etc/dnf/automatic.conf}"
    fi
}

is_centos() { grep -qE '^ID="?centos"?$' "${OS_RELEASE:-/etc/os-release}" 2>/dev/null; }

valid_time() { [[ "$1" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; }

# dnf 系统用自带定时器处理重启；$1 为 HH:MM，空表示关闭
set_dnf_reboot_timer() {
    local dir="${SYSTEMD_DIR:-/etc/systemd/system}" t="$1"
    if [ -z "$t" ]; then
        if [ -f "$dir/vn-auto-reboot.timer" ]; then
            systemctl disable --now vn-auto-reboot.timer || return 1
            rm -f "$dir/vn-auto-reboot.timer" "$dir/vn-auto-reboot.service"
            systemctl daemon-reload
        fi
        return 0
    fi
    command -v needs-restarting &>/dev/null || dnf install -y dnf-utils || return 1
    cat > "$dir/vn-auto-reboot.service" <<'EOF' || return 1
[Unit]
Description=Reboot if updates require it

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'needs-restarting -r >/dev/null 2>&1; [ $$? -ne 1 ] || systemctl reboot'
EOF
    cat > "$dir/vn-auto-reboot.timer" <<EOF || return 1
[Unit]
Description=Daily reboot check

[Timer]
OnCalendar=*-*-* $t:00

[Install]
WantedBy=timers.target
EOF
    systemctl daemon-reload && systemctl enable vn-auto-reboot.timer && systemctl restart vn-auto-reboot.timer
}

auto_reboot_time() {
    if command -v apt-get &>/dev/null; then
        apt-config dump Unattended-Upgrade::Automatic-Reboot 2>/dev/null | grep -q '"true"' || return 0
        apt-config dump Unattended-Upgrade::Automatic-Reboot-Time 2>/dev/null | cut -d'"' -f2
    else
        sed -n 's/^OnCalendar=\*-\*-\* \(..:..\):00$/\1/p' "${SYSTEMD_DIR:-/etc/systemd/system}/vn-auto-reboot.timer" 2>/dev/null
    fi
}

# $1: on | off   $2: 重启时间 HH:MM（可空）
set_auto_update() {
    local action="$1" reboot_at="${2:-}" conf
    if command -v apt-get &>/dev/null; then
        conf="${APT_AUTO_CONF:-/etc/apt/apt.conf.d/52vn-auto-upgrades}"
        local flag=0 reboot=false
        [ "$action" = on ] && [ -n "$reboot_at" ] && reboot=true
        if [ "$action" = on ]; then
            flag=1
            apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y unattended-upgrades || return 1
        fi
        cat > "$conf" <<EOF || return 1
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "$flag";
Unattended-Upgrade::Automatic-Reboot "$reboot";
Unattended-Upgrade::Automatic-Reboot-Time "${reboot_at:-04:00}";
EOF
        if [ "$action" = on ]; then
            systemctl enable --now apt-daily.timer apt-daily-upgrade.timer || return 1
        fi
    elif command -v dnf &>/dev/null; then
        if [ "$action" = off ]; then
            set_dnf_reboot_timer "" && systemctl disable --now dnf-automatic.timer
            return
        fi
        if is_centos; then
            printf "${RED}CentOS 源通常不含安全公告信息，仅安全更新可能什么都不会安装，未做任何修改。${NC}\n"
            return 1
        fi
        conf="${DNF_AUTO_CONF:-/etc/dnf/automatic.conf}"
        dnf install -y dnf-automatic || return 1
        if [ ! -f "$conf" ]; then
            printf "${RED}找不到 %s（dnf5 系统的配置方式不同，本脚本暂不支持）。${NC}\n" "$conf"
            return 1
        fi
        [ -f "$conf.vnbak" ] || cp -p "$conf" "$conf.vnbak"
        sed -i -E -e 's/^[[:space:]]*upgrade_type[[:space:]]*=.*/upgrade_type = security/' \
                  -e 's/^[[:space:]]*apply_updates[[:space:]]*=.*/apply_updates = yes/' "$conf"
        systemctl enable --now dnf-automatic.timer || return 1
        set_dnf_reboot_timer "$reboot_at" || return 1
    else
        printf "${RED}当前系统不支持（仅支持 apt 和 dnf）。${NC}\n"
        return 1
    fi
}

auto_update_menu() {
    cls
    printf "${BLUE}===== 自动安全更新 =====${NC}\n"
    local action="${1:-}" reboot_at="${2:-}" rc=0
    if auto_update_enabled; then
        printf "当前状态: ${GREEN}已开启${NC}\n"
        local cur
        cur=$(auto_reboot_time)
        printf "自动重启: %s\n" "${cur:-关闭}"
        if is_centos; then
            printf "${YELLOW}警告: CentOS 上的仅安全更新可能实际没有安装任何补丁。${NC}\n"
        fi
    else
        printf "当前状态: ${YELLOW}未开启${NC}\n"
    fi
    if [ -z "$action" ]; then
        local c
        read -rp "1. 开启  2. 关闭  0. 返回: " c
        case $c in 1) action=on ;; 2) action=off ;; *) return 0 ;; esac
        if [ "$action" = on ]; then
            read -rp "需要时自动重启？输入时间 HH:MM（服务器时区），留空则不重启: " reboot_at
        fi
    fi
    if [ -n "$reboot_at" ] && ! valid_time "$reboot_at"; then
        printf "${RED}时间格式应为 HH:MM，例如 04:30。${NC}\n"
        pause "按回车键继续..."
        return 2
    fi
    case "$action" in
        status) auto_update_enabled || rc=3 ;;
        on)
            if set_auto_update on "$reboot_at" && auto_update_enabled; then
                printf "${GREEN}✔ 已开启自动安全更新（自动重启: %s）。${NC}\n" "${reboot_at:-关闭}"
            else
                rc=1
                printf "${RED}✘ 开启失败，请查看上面的输出。${NC}\n"
            fi ;;
        off)
            if set_auto_update off; then
                printf "${GREEN}✔ 已关闭自动安全更新。${NC}\n"
            else
                rc=1
                printf "${RED}✘ 关闭失败。${NC}\n"
            fi ;;
    esac
    pause "按回车键继续..."
    return $rc
}

# 只列出，不安装。返回值：0 无可升级，100 有，1 出错
list_all_updates() {
    cls
    printf "${BLUE}===== 全部可升级软件包 =====${NC}\n"
    local raw rc list
    if command -v apt-get &>/dev/null; then
        if ! raw=$(apt-get update -qq -o APT::Update::Error-Mode=any 2>&1) \
            || ! raw=$(LC_ALL=C apt-get -s dist-upgrade 2>&1); then
            printf "${RED}检查失败：${NC}\n%s\n" "$raw"
            pause "按回车键返回..."
            return 1
        fi
        # 模拟输出: Inst 包名 [旧版本] (新版本 来源 [架构])
        list=$(echo "$raw" | awk '$1=="Inst" {
            line=$0; sub(/^[^(]*\(/, "", line); sub(/ \[[^]]*\]\).*$/, "", line)
            sub(/^[^ ]+ /, "", line)
            tag = (line ~ /(^|, )(Debian|Ubuntu)/) ? "官方" : "第三方"
            printf "%s\t%s\t%s\n", tag, $2, line }')
    else
        local pm=yum
        command -v dnf &>/dev/null && pm=dnf
        raw=$($pm -q check-update 2>&1)
        rc=$?
        if [ "$rc" -ne 0 ] && [ "$rc" -ne 100 ]; then
            printf "${RED}检查失败（退出码 %s）：${NC}\n%s\n" "$rc" "$raw"
            pause "按回车键返回..."
            return 1
        fi
        list=$(echo "$raw" | awk '/^Obsoleting/ {exit}
            NF==3 && $1 ~ /\.[A-Za-z0-9_]+$/ {
            r = tolower($3)
            tag = (r ~ /^(baseos|appstream|crb|powertools|extras|updates|fedora|base)$/ \
                || r ~ /^(rhel|codeready-builder-for-rhel)-.*-rpms$/ \
                || r ~ /^ol[0-9]+_(baseos|appstream|uekr|codeready|latest)/) ? "官方" : "第三方"
            printf "%s\t%s\t%s\n", tag, $1, $3 }')
    fi

    rc=0
    if [ -z "$list" ]; then
        printf "${GREEN}✔ 没有可升级的软件包。${NC}\n"
    else
        rc=100
        printf "总数: %s，其中第三方: %s\n\n" "$(echo "$list" | wc -l)" "$(echo "$list" | grep -c '^第三方' || true)"
        # 第三方排在前面
        { echo "$list" | grep '^第三方'; echo "$list" | grep '^官方'; } \
            | awk -F'\t' '{printf "  [%s] %s  (%s)\n", $1, $2, $3}'
        printf "\n${YELLOW}仅列出，未安装任何内容。容器镜像和手动安装的软件不在此清单内。${NC}\n"
    fi
    pause "按回车键继续..."
    return $rc
}

system_opt_menu() {
    while true; do
        clear
        printf "${BLUE}===== 系统信息与优化 =====${NC}\n"
        echo "1. 查看系统与网络信息"
        echo "2. 安装/开启 BBR"
        echo "3. 虚拟内存配置 (Swap)"
        echo "4. 检查/安装安全更新"
        echo "5. 时间同步检查"
        echo "6. 自动安全更新 (开启/关闭)"
        echo "7. 查看全部可升级软件包"
        echo "0. 返回上级菜单"
        read -rp "请选择: " opt_choice || break
        case $opt_choice in
            1) show_system_info ;;
            2) install_bbr ;;
            3) config_swap ;;
            4) check_security_updates ;;
            5) check_time_sync ;;
            6) auto_update_menu ;;
            7) list_all_updates ;;
            0) break ;;
            *) printf "${RED}无效选项${NC}\n"; sleep 1 ;;
        esac
    done
}

usage() {
    cat <<EOF
用法: $(basename "$0") [命令]
  (无参数)          进入交互菜单
  info              系统与网络信息
  bbr               开启 BBR
  swap <MB> [-y]    创建/替换 swap
  updates --check   只检查安全更新（退出码 0 无，100 有，1 出错）
  updates [-y]      检查并安装安全更新
  updates --all     列出全部可升级包并标注第三方源（退出码同 --check）
  auto on [HH:MM]   开启自动安全更新；带时间则需要时在该时间重启
  auto off          关闭自动安全更新和自动重启
  auto status       查看状态（退出码 0 已开启，3 未开启）
  time              时间同步检查（未同步时退出码 1）
  help              显示帮助
EOF
}

run_cli() {
    CLI_MODE=1
    local cmd="$1" check=0 size="" at="" arg
    shift
    for arg in "$@"; do
        case "$cmd:$arg" in
            swap:-y|updates:-y) ASSUME_YES=1 ;;
            updates:--check) check=1 ;;
            updates:--all) check=all ;;
            auto:on|auto:off|auto:status) [ -z "$size" ] || { usage; return 2; }; size="$arg" ;;
            swap:*[!0-9]*) usage; return 2 ;;
            swap:*) [ -z "$size" ] || { usage; return 2; }; size="$arg" ;;
            auto:[0-9]*) [ "$size" = on ] && [ -z "$at" ] || { usage; return 2; }; at="$arg" ;;
            *) usage; return 2 ;;
        esac
    done
    case "$cmd" in
        info) show_system_info ;;
        bbr) install_bbr ;;
        swap) [ -n "$size" ] || { usage; return 2; }; config_swap "$size" ;;
        updates)
            if [ "$check" = all ]; then list_all_updates; else check_security_updates "$check"; fi ;;
        auto) [ -n "$size" ] || { usage; return 2; }; auto_update_menu "$size" "$at" ;;
        time) check_time_sync ;;
        help|-h|--help) usage ;;
        *) usage; return 2 ;;
    esac
}

# 仅在直接执行且带参数时走 CLI；被主脚本 source 时仍进入菜单
if [[ "${BASH_SOURCE[0]}" == "$0" && $# -gt 0 ]]; then
    run_cli "$@"
    exit $?
fi
system_opt_menu
