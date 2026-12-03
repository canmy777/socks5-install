#!/bin/bash
# Dante SOCKS5 一键搭建脚本
# 适用：Ubuntu 24.04 (apt)，甲骨文 / RackNerd VPS
# 用法：
#   sudo bash socks5.sh [用户名] [密码] [端口]
#   不填则用户名、密码、端口全部随机生成；填了就用填的
#   运行后显示菜单：1 安装 socks5，2 服务管理，0 退出
# 示例：
#   sudo bash socks5.sh
#   sudo bash socks5.sh myuser mypass123 1080
# 装好后也可用 socks5 命令管理：
#   socks5 info / status / start / stop / restart / add / del / list / uninstall
set -e

# ---------- 颜色 ----------
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; NC='\033[0m'
info()  { echo -e "${GREEN}[i]${NC} $*"; }
warn()  { echo -e "${YELLOW}[!]${NC} $*"; }
error() { echo -e "${RED}[x]${NC} $*"; exit 1; }

# ---------- 必须是 root ----------
if [ "$(id -u)" -ne 0 ]; then
    error "请用 root 或 sudo 运行：sudo bash $0"
fi

# 命令行参数（安装时用作用户名/密码/端口，不填则随机生成）
ARG_USER="${1:-}"
ARG_PASS="${2:-}"
ARG_PORT="${3:-}"

# ---------- 安装 socks5 ----------
install_socks5() {

# ---------- 参数（不填则全部随机生成） ----------
rand_str() { # $1=长度，生成小写字母+数字
    tr -dc 'a-z0-9' < /dev/urandom | head -c "$1"
}
rand_pass() {
    openssl rand -base64 12 | tr -d '/+=' | head -c 16
}
rand_port() {
    local p
    while true; do
        p=$(shuf -i 10000-60000 -n 1)
        if ! ss -tln 2>/dev/null | grep -qw "$p"; then
            echo "$p"
            return
        fi
    done
}

PROXY_USER="${ARG_USER:-}"
PROXY_PASS="${ARG_PASS:-}"
PROXY_PORT="${ARG_PORT:-}"

if [ -z "$PROXY_USER" ]; then
    PROXY_USER="u$(rand_str 8)"
    info "随机生成用户名：$PROXY_USER"
fi
if [ -z "$PROXY_PASS" ]; then
    PROXY_PASS=$(rand_pass)
    info "随机生成密码：$PROXY_PASS"
fi
if [ -z "$PROXY_PORT" ]; then
    PROXY_PORT=$(rand_port)
    info "随机生成端口：$PROXY_PORT"
fi

# ---------- 检测网卡 ----------
IFACE=$(ip route 2>/dev/null | awk '/^default/ {print $5; exit}')
if [ -z "$IFACE" ]; then
    IFACE="ens3"
    warn "未检测到默认网卡，使用 $IFACE（若启动失败请改配置里的网卡名）"
else
    info "检测到网卡：$IFACE"
fi

# ---------- 检测系统 ----------
if ! command -v apt >/dev/null 2>&1; then
    error "只支持 apt 系发行版（Ubuntu/Debian）"
fi

# ---------- apt 更新（带重试；镜像同步失败时切大阪镜像再试） ----------
info "更新 apt 索引..."
apt_update_ok=0
for i in 1 2 3; do
    apt clean
    if apt update; then
        apt_update_ok=1
        break
    fi
    warn "apt update 第 $i 次失败，10 秒后重试..."
    sleep 10
done
if [ "$apt_update_ok" -eq 0 ]; then
    warn "apt 更新多次失败，尝试切换到大阪区域镜像..."
    SRC_FILE=""
    for f in /etc/apt/sources.list.d/ubuntu.sources /etc/apt/sources.list; do
        if [ -f "$f" ] && grep -q "ports.ubuntu.com" "$f" 2>/dev/null; then
            SRC_FILE="$f"
            break
        fi
    done
    if [ -n "$SRC_FILE" ]; then
        cp "$SRC_FILE" "${SRC_FILE}.bak"
        sed -i 's|ports.ubuntu.com|ap-osaka-1-ad-1.clouds.ports.ubuntu.com|g' "$SRC_FILE"
        info "已切换镜像源：$SRC_FILE"
        apt clean && apt update || error "apt 更新仍失败，请稍后再试"
    else
        error "apt 更新失败，且未找到可切换的源文件，请稍后再试"
    fi
fi

# ---------- 安装 dante-server ----------
info "安装 dante-server..."
DEBIAN_FRONTEND=noninteractive apt install -y dante-server || error "dante-server 安装失败"

# ---------- 创建代理账号 ----------
getent group socks5 >/dev/null || groupadd socks5
if id "$PROXY_USER" >/dev/null 2>&1; then
    info "用户 $PROXY_USER 已存在，直接改密码"
else
    useradd -m -s /usr/sbin/nologin "$PROXY_USER"
    info "已创建用户 $PROXY_USER"
fi
echo "$PROXY_USER:$PROXY_PASS" | chpasswd
usermod -aG socks5 "$PROXY_USER"
# 保存账号（仅 root 可读，供 socks5 info 显示）
ACCOUNTS_FILE="/root/socks5-accounts.txt"
touch "$ACCOUNTS_FILE"; chmod 600 "$ACCOUNTS_FILE"
if grep -q "^$PROXY_USER:" "$ACCOUNTS_FILE" 2>/dev/null; then
    sed -i "s|^$PROXY_USER:.*|$PROXY_USER:$PROXY_PASS|" "$ACCOUNTS_FILE"
else
    echo "$PROXY_USER:$PROXY_PASS" >> "$ACCOUNTS_FILE"
fi

# ---------- 写 Dante 配置 ----------
info "写入 /etc/danted.conf ..."
cp /etc/danted.conf /etc/danted.conf.bak 2>/dev/null || true
cat > /etc/danted.conf <<EOF
logoutput: syslog
internal: $IFACE port = $PROXY_PORT
external: $IFACE
clientmethod: none
socksmethod: username
user.privileged: root
user.notprivileged: nobody

client pass {
    from: 0.0.0.0/0 to: 0.0.0.0/0
    log: error
}
socks pass {
    from: 0.0.0.0/0 to: 0.0.0.0/0
    log: error
}
EOF

# ---------- 安装 socks5 管理命令 ----------
info "安装 socks5 管理命令..."
cat > /usr/local/bin/socks5 <<'SOCKS5_EOF'
#!/bin/bash
# socks5 管理命令
#   socks5 info        # 查看连接信息
#   socks5 status      # 查看服务状态
#   socks5 start       # 启动服务
#   socks5 stop        # 停止服务
#   socks5 restart     # 重启服务
#   socks5 add         # 添加用户
#   socks5 del         # 删除用户
#   socks5 list        # 查看用户列表
#   socks5 uninstall   # 一键卸载
ACCOUNTS_FILE="/root/socks5-accounts.txt"
CONF="/etc/danted.conf"

need_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "请用 root 或 sudo 运行"
        exit 1
    fi
}

get_port() {
    grep -oP 'internal:\s*\S+\s+port\s*=\s*\K[0-9]+' "$CONF" 2>/dev/null || echo "1080"
}

get_ip() {
    curl -s --max-time 8 https://ifconfig.me 2>/dev/null || curl -s --max-time 8 https://api.ipify.org 2>/dev/null || echo "你的VPS公网IP"
}

usage() {
    echo "用法：socks5 <命令>"
    echo "  info        # 查看连接信息"
    echo "  status      # 查看服务状态"
    echo "  start       # 启动服务"
    echo "  stop        # 停止服务"
    echo "  restart     # 重启服务"
    echo "  add         # 添加用户"
    echo "  del         # 删除用户"
    echo "  list        # 查看用户列表"
    echo "  uninstall   # 一键卸载"
}

cmd="${1:-}"
case "$cmd" in
  info)
    PORT=$(get_port)
    IP=$(get_ip)
    echo "=============================================="
    echo "  SOCKS5 连接信息"
    echo "=============================================="
    echo "  地址： $IP"
    echo "  端口： $PORT"
    echo "  账号："
    if [ -f "$ACCOUNTS_FILE" ] && [ -s "$ACCOUNTS_FILE" ]; then
        while IFS=: read -r u p; do
            [ -n "$u" ] && echo "    $u / $p"
        done < "$ACCOUNTS_FILE"
    else
        echo "    （无记录，用 socks5 add 添加用户）"
    fi
    echo
    echo "  测试命令："
    echo "  curl -x socks5://用户名:密码@$IP:$PORT https://ifconfig.me"
    echo "=============================================="
    ;;
  status)
    systemctl status danted --no-pager 2>/dev/null || echo "danted 服务不存在或未安装"
    echo
    if ss -tlnp 2>/dev/null | grep -qw "$(get_port)"; then
        ss -tlnp 2>/dev/null | grep -w "$(get_port)"
    else
        echo "端口 $(get_port) 未在监听"
    fi
    ;;
  start)
    need_root
    systemctl start danted && echo "已启动"
    ;;
  stop)
    need_root
    systemctl stop danted && echo "已停止"
    ;;
  restart)
    need_root
    systemctl restart danted && echo "已重启"
    ;;
  add)
    need_root
    USERNAME="${2:-}"
    PASSWORD="${3:-}"
    if [ -z "$USERNAME" ]; then
        USERNAME="u$(tr -dc 'a-z0-9' < /dev/urandom | head -c 8)"
        echo "随机生成用户名：$USERNAME"
    fi
    if [ -z "$PASSWORD" ]; then
        PASSWORD=$(openssl rand -base64 12 | tr -d '/+=' | head -c 16)
        echo "随机生成密码：$PASSWORD"
    fi
    if id "$USERNAME" >/dev/null 2>&1; then
        echo "用户 $USERNAME 已存在，更新密码"
    else
        useradd -m -s /usr/sbin/nologin "$USERNAME"
    fi
    echo "$USERNAME:$PASSWORD" | chpasswd
    getent group socks5 >/dev/null || groupadd socks5
    usermod -aG socks5 "$USERNAME"
    touch "$ACCOUNTS_FILE"; chmod 600 "$ACCOUNTS_FILE"
    if grep -q "^$USERNAME:" "$ACCOUNTS_FILE" 2>/dev/null; then
        sed -i "s|^$USERNAME:.*|$USERNAME:$PASSWORD|" "$ACCOUNTS_FILE"
    else
        echo "$USERNAME:$PASSWORD" >> "$ACCOUNTS_FILE"
    fi
    echo "已添加用户 $USERNAME"
    ;;
  del)
    need_root
    USERNAME="${2:-}"
    if [ -z "$USERNAME" ]; then
        read -rp "要删除的用户名： " USERNAME
    fi
    [ -z "$USERNAME" ] && { echo "用户名不能为空"; exit 1; }
    if id "$USERNAME" >/dev/null 2>&1; then
        userdel -r "$USERNAME" 2>/dev/null || userdel "$USERNAME" 2>/dev/null
        echo "已删除用户 $USERNAME"
    else
        echo "用户 $USERNAME 不存在"
    fi
    sed -i "/^$USERNAME:/d" "$ACCOUNTS_FILE" 2>/dev/null
    ;;
  list)
    echo "SOCKS5 用户列表："
    if getent group socks5 >/dev/null; then
        members=$(getent group socks5 | cut -d: -f4 | tr ',' '\n' | grep -v '^$')
        if [ -n "$members" ]; then
            echo "$members"
        else
            echo "（无）"
        fi
    else
        echo "（无）"
    fi
    ;;
  uninstall)
    need_root
    read -rp "确定要卸载 SOCKS5（danted + 配置 + 所有代理用户）吗？[y/N] " ans
    case "$ans" in
      y|Y|yes|YES)
        systemctl stop danted 2>/dev/null
        systemctl disable danted 2>/dev/null
        DEBIAN_FRONTEND=noninteractive apt remove -y --purge dante-server 2>/dev/null
        apt autoremove -y 2>/dev/null
        if getent group socks5 >/dev/null; then
            for u in $(getent group socks5 | cut -d: -f4 | tr ',' ' '); do
                [ -n "$u" ] && userdel -r "$u" 2>/dev/null
            done
            groupdel socks5 2>/dev/null
        fi
        rm -f "$CONF" "$ACCOUNTS_FILE" /usr/local/bin/socks5
        echo "已卸载"
        ;;
      *)
        echo "已取消"
        ;;
    esac
    ;;
  *)
    usage
    ;;
esac
SOCKS5_EOF
chmod +x /usr/local/bin/socks5
info "socks5 管理命令已安装到 /usr/local/bin/socks5"

# ---------- 防火墙 ----------
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow "$PROXY_PORT"/tcp
    info "ufw 已放行 $PROXY_PORT/tcp"
else
    warn "ufw 未启用或未安装，跳过系统防火墙设置"
fi
warn "别忘了在甲骨文控制台 VCN 安全列表入方向放行 TCP $PROXY_PORT（来源 0.0.0.0/0）"

# ---------- 启动服务 ----------
info "启动 danted..."
systemctl restart danted
systemctl enable danted
sleep 1
if systemctl is-active --quiet danted; then
    info "danted 运行正常"
else
    error "danted 启动失败，查看日志：journalctl -xeu danted"
fi

# ---------- 获取公网 IP 并输出结果 ----------
PUB_IP=$(curl -s --max-time 10 https://ifconfig.me 2>/dev/null || curl -s --max-time 10 https://api.ipify.org 2>/dev/null || echo "你的VPS公网IP")
echo
echo "=============================================="
echo "  SOCKS5 搭建完成"
echo "=============================================="
echo "  地址： $PUB_IP"
echo "  端口： $PROXY_PORT"
echo "  用户： $PROXY_USER"
echo "  密码： $PROXY_PASS"
echo
echo "  测试命令（在你电脑上跑）："
echo "  curl -x socks5://$PROXY_USER:$PROXY_PASS@$PUB_IP:$PROXY_PORT https://ifconfig.me"
echo
echo "  浏览器 / 客户端填："
echo "  类型 SOCKS5，地址 $PUB_IP，端口 $PROXY_PORT，用户名 $PROXY_USER，密码 $PROXY_PASS"
echo
echo "  管理命令："
echo "    socks5 info        # 查看连接信息"
echo "    socks5 status      # 查看服务状态"
echo "    socks5 start       # 启动服务"
echo "    socks5 stop        # 停止服务"
echo "    socks5 restart     # 重启服务"
echo "    socks5 add         # 添加用户"
echo "    socks5 del         # 删除用户"
echo "    socks5 list        # 查看用户列表"
echo "    socks5 uninstall   # 一键卸载"
echo "=============================================="
}

# ---------- 服务管理子菜单 ----------
service_menu() {
    if ! command -v socks5 >/dev/null 2>&1; then
        echo "socks5 管理命令未安装，请先选 1 安装 socks5"
        return 0
    fi
    while true; do
        echo
        echo "=============================================="
        echo "  SOCKS5 服务管理"
        echo "=============================================="
        echo "  1. 查看连接信息"
        echo "  2. 查看服务状态"
        echo "  3. 启动服务"
        echo "  4. 停止服务"
        echo "  5. 重启服务"
        echo "  6. 添加用户"
        echo "  7. 删除用户"
        echo "  8. 查看用户列表"
        echo "  9. 一键卸载"
        echo "  0. 返回主菜单"
        echo "=============================================="
        read -rp "请输入选项 [0-9]: " choice
        case "$choice" in
            1) socks5 info || true ;;
            2) socks5 status || true ;;
            3) socks5 start || true ;;
            4) socks5 stop || true ;;
            5) socks5 restart || true ;;
            6) socks5 add || true ;;
            7) socks5 del || true ;;
            8) socks5 list || true ;;
            9) socks5 uninstall || true ;;
            0) return 0 ;;
            *) echo "无效选项，请重新输入" ;;
        esac
        echo
        read -rp "按回车继续..." _ || true
    done
}

# ---------- 主菜单 ----------
main_menu() {
    while true; do
        echo
        echo "=============================================="
        echo "  SOCKS5 一键脚本"
        echo "=============================================="
        echo "  1. 安装 socks5"
        echo "  2. 服务管理"
        echo "  0. 退出脚本"
        echo "=============================================="
        read -rp "请输入选项 [0-2]: " choice
        case "$choice" in
            1) install_socks5 || warn "安装失败，请检查上面的错误" ;;
            2) service_menu ;;
            0) echo "退出"; exit 0 ;;
            *) echo "无效选项，请重新输入" ;;
        esac
    done
}

main_menu
