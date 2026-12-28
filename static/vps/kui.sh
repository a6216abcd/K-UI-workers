#!/bin/sh

set -eu

# ==========================================
# KUI Serverless 集群节点 - 智能跨系统安装脚本 (用户级隔离版)
# 支持: Ubuntu 18-24 / Debian 10-13 / Alpine Linux
#
# 默认行为（Debian/Ubuntu + systemd）：两阶段自降权安装
#   [root 阶段]   装依赖 → 建专用用户 → enable-linger → 可选 BBR sysctl 调优
#                 → 以专用用户身份重新执行本脚本（--user-phase）
#   [user 阶段]   全部文件装进 ~/.kui，服务用 systemctl --user 管理，
#                 宿主机除 sysctl 调优外零写入，卸载 = 删目录 + 删用户
#
# 回退: --legacy 强制旧版 root 安装（/opt/kui + 系统级服务 + 住宅代理模块）
#       Alpine 无 systemd，自动走 --legacy
#
# 参数:
#   --api URL --ip IP --token TOKEN   必填
#   --proxy-api URL                   外部住宅代理控制器（仅 legacy 模式生效）
#   --user NAME                       专用用户名（默认 kui）
#   --legacy                          强制 root 全量安装
#   --no-tune                         跳过 root 阶段的 BBR/conntrack sysctl 调优
# ==========================================

API_URL=""; VPS_IP=""; TOKEN=""; PROXY_API_URL=""
KUI_USER="${KUI_USER:-kui}"
LEGACY=0; NO_TUNE=0; USER_PHASE=0

while [ "$#" -gt 0 ]; do
    case $1 in
        --api) [ "$#" -ge 2 ] || { echo "--api 缺少参数"; exit 1; }; API_URL="$2"; shift ;;
        --ip) [ "$#" -ge 2 ] || { echo "--ip 缺少参数"; exit 1; }; VPS_IP="$2"; shift ;;
        --token) [ "$#" -ge 2 ] || { echo "--token 缺少参数"; exit 1; }; TOKEN="$2"; shift ;;
        --proxy-api) [ "$#" -ge 2 ] || { echo "--proxy-api 缺少参数"; exit 1; }; PROXY_API_URL="$2"; shift ;;
        --user) [ "$#" -ge 2 ] || { echo "--user 缺少参数"; exit 1; }; KUI_USER="$2"; shift ;;
        --legacy) LEGACY=1 ;;
        --no-tune) NO_TUNE=1 ;;
        --user-phase) USER_PHASE=1 ;;
        *) echo "未知参数: $1"; exit 1 ;;
    esac
    shift
done

if [ -z "$API_URL" ] || [ -z "$VPS_IP" ] || [ -z "$TOKEN" ]; then
    echo "❌ 错误: 缺少必要参数！"
    exit 1
fi

case "$API_URL" in https://*) ;; *) echo "❌ --api 必须使用 https://"; exit 1 ;; esac
case "$API_URL" in *'@'*|*'#'*) echo "❌ --api 不能包含用户信息或 fragment"; exit 1 ;; esac
if [ -n "$PROXY_API_URL" ]; then
    case "$PROXY_API_URL" in https://*) ;; *) echo "❌ --proxy-api 必须使用 https://"; exit 1 ;; esac
fi

if [ -f /etc/os-release ]; then
    . /etc/os-release
    OS="${ID:-}"
else
    echo "❌ 无法识别操作系统，脚本退出。"
    exit 1
fi

case "$OS" in
    alpine|debian|ubuntu) ;;
    *) echo "不支持的发行版: $OS"; exit 1 ;;
esac

export CURL_USER_AGENT="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/115.0.0.0 Safari/537.36"

# ---------- 共享辅助 ----------
# 校验 Worker 下发组件的 SHA256 + HMAC 清单（与 Worker 端 updateManifest 对应）
verify_agent_manifest() {
    component="$1"; file="$2"; headers="$3"
    expected_sha=$(tr -d '\r' < "$headers" | awk '/^[Xx]-[Aa]gent-[Ss][Hh][Aa]256:/ {print tolower($2)}' | tail -n 1)
    version=$(tr -d '\r' < "$headers" | awk '/^[Xx]-[Aa]gent-[Mm]anifest-[Vv]ersion:/ {print $2}' | tail -n 1)
    expected_length=$(tr -d '\r' < "$headers" | awk '/^[Xx]-[Aa]gent-[Ll]ength:/ {print $2}' | tail -n 1)
    supplied_mac=$(tr -d '\r' < "$headers" | awk '/^[Xx]-[Aa]gent-[Mm][Aa][Cc]:/ {print tolower($2)}' | tail -n 1)
    actual_sha=$(sha256sum "$file" | awk '{print $1}')
    actual_length=$(wc -c < "$file" | tr -d ' ')
    expected_mac=$(printf 'v1\n%s\n%s\n%s\n' "$component" "$expected_sha" "$actual_length" | openssl dgst -sha256 -mac HMAC -macopt "key:${TOKEN}" | awk '{print tolower($NF)}')
    [ "$version" = "1" ] && [ "$expected_length" = "$actual_length" ] && [ -n "$expected_sha" ] && [ "$expected_sha" = "$actual_sha" ] && [ -n "$supplied_mac" ] && [ "$supplied_mac" = "$expected_mac" ]
}

# 下载 sing-box 到指定目录（SHA256 校验，与 Worker core-manifest 默认版本一致）
download_singbox() {
    dest_dir="$1"
    ARCH=$(uname -m)
    case "$ARCH" in
        x86_64) SB_ARCH="amd64" ;;
        aarch64) SB_ARCH="arm64" ;;
        *) echo "不支持的 CPU 架构: $ARCH"; exit 1 ;;
    esac
    SB_VER="1.13.14"
    SB_SUFFIX="linux-${SB_ARCH}-glibc"
    [ "$OS" = "alpine" ] && SB_SUFFIX="linux-${SB_ARCH}-musl"
    curl -fL --retry 3 -o sing-box.tar.gz -A "$CURL_USER_AGENT" "https://github.com/SagerNet/sing-box/releases/download/v${SB_VER}/sing-box-${SB_VER}-${SB_SUFFIX}.tar.gz"
    case "$SB_SUFFIX" in
        linux-amd64-glibc) EXPECTED_SHA="aae9172317c61760aae3dafcde889b2e51b7ea590c40d2b3c7ccdeae14b361b6" ;;
        linux-amd64-musl) EXPECTED_SHA="d5b46de6498427bccfeb87dbafcde4dbefdfe35680020d07d286ad915f0bfb34" ;;
        linux-arm64-glibc) EXPECTED_SHA="08d37b2bf12145ec44307333490cecca4c917df054cd8e27a210f8d9cdbe0fd9" ;;
        linux-arm64-musl) EXPECTED_SHA="edec18488af35a93cf8b362063146fdd7b557ef9862710ee77a1f4adb5c70118" ;;
        *) echo "❌ 不支持的 sing-box 构建: $SB_SUFFIX"; exit 1 ;;
    esac
    ACTUAL_SHA=$(sha256sum sing-box.tar.gz | awk '{print $1}')
    [ "$ACTUAL_SHA" = "$EXPECTED_SHA" ] || { echo "❌ sing-box SHA256 校验失败"; exit 1; }
    tar -xzf sing-box.tar.gz
    test -x "sing-box-${SB_VER}-${SB_SUFFIX}/sing-box"
    mkdir -p "$dest_dir"
    mv "sing-box-${SB_VER}-${SB_SUFFIX}/sing-box" "$dest_dir/sing-box"
    chmod +x "$dest_dir/sing-box"
    rm -rf sing-box.tar.gz "sing-box-${SB_VER}-${SB_SUFFIX}"
}

# ---------- 内核兼容性探针 ----------
# 覆盖 KUI 8 合 1 全部入站类型 + wireguard endpoint + clash api，
# 密钥由候选二进制自己 generate（零硬编码），全部监听 127.0.0.1 高位端口
build_probe_config() {
    candidate="$1"; out="$2"
    WORK_DIR=$(mktemp -d /tmp/kui-core-probe.XXXXXX)
    openssl req -x509 -newkey rsa:2048 -keyout "$WORK_DIR/key.pem" -out "$WORK_DIR/cert.pem" -days 2 -nodes -subj "/CN=probe" >/dev/null 2>&1 || return 1
    R=$("$candidate" generate reality-keypair) || return 1
    W=$("$candidate" generate wg-keypair) || return 1
    RP=$(printf '%s\n' "$R" | awk '/PrivateKey:/ {print $2}')
    RPUB=$(printf '%s\n' "$R" | awk '/PublicKey:/ {print $2}')
    WP=$(printf '%s\n' "$W" | awk '/PrivateKey:/ {print $2}')
    WPUB=$(printf '%s\n' "$W" | awk '/PublicKey:/ {print $2}')
    [ -n "$RP" ] && [ -n "$RPUB" ] && [ -n "$WP" ] && [ -n "$WPUB" ] || return 1
    REALITY_PRIV="$RP" WG_PRIV="$WP" CERT="$WORK_DIR/cert.pem" KEY="$WORK_DIR/key.pem" PROBE_OUT="$out" python3 <<'PYEOF'
import json, os
def tls(): return {"enabled": True, "certificate_path": os.environ["CERT"], "key_path": os.environ["KEY"]}
UUID = "b831381d-6324-4d53-ad4f-8cda48b30811"
cfg = {
 "log": {"level": "warn"},
 "inbounds": [
  {"type": "vless", "tag": "p1", "listen": "127.0.0.1", "listen_port": 19191,
   "users": [{"name": "u", "uuid": UUID, "flow": "xtls-rprx-vision"}],
   "tls": {"enabled": True, "server_name": "addons.mozilla.org",
           "reality": {"enabled": True, "handshake": {"server": "addons.mozilla.org", "server_port": 443},
                       "private_key": os.environ["REALITY_PRIV"], "short_id": ["0123abcd"]}}},
  {"type": "hysteria2", "tag": "p2", "listen": "127.0.0.1", "listen_port": 19192,
   "users": [{"name": "u", "password": "probe"}], "tls": tls()},
  {"type": "tuic", "tag": "p3", "listen": "127.0.0.1", "listen_port": 19193,
   "users": [{"name": "u", "uuid": UUID, "password": "probe"}], "tls": tls()},
  {"type": "trojan", "tag": "p4", "listen": "127.0.0.1", "listen_port": 19194,
   "users": [{"name": "u", "password": "probe"}], "tls": tls()},
  {"type": "anytls", "tag": "p5", "listen": "127.0.0.1", "listen_port": 19195,
   "users": [{"name": "u", "password": "probe"}], "tls": tls()},
  {"type": "naive", "tag": "p6", "listen": "127.0.0.1", "listen_port": 19196,
   "users": [{"username": "u", "password": "probe"}], "tls": tls()},
  {"type": "vmess", "tag": "p7", "listen": "127.0.0.1", "listen_port": 19197,
   "users": [{"name": "u", "uuid": UUID, "alterId": 0}]},
  {"type": "shadowsocks", "tag": "p8", "listen": "127.0.0.1", "listen_port": 19198,
   "method": "aes-128-gcm", "password": "probe-pass-1234"},
 ],
 "endpoints": [
  {"type": "wireguard", "tag": "wg", "address": ["172.19.0.1/30"],
   "private_key": os.environ["WG_PRIV"],
   "peers": [{"address": "127.0.0.1", "port": 19199, "public_key": os.environ["WG_PRIV"], "allowed_ips": ["172.19.0.2/32"]}]},
 ],
 "outbounds": [{"type": "direct", "tag": "direct"}],
 "experimental": {"clash_api": {"external_controller": "127.0.0.1:19190"},
                  "cache_file": {"enabled": False}},
}
json.dump(cfg, open(os.environ["PROBE_OUT"], "w"))
PYEOF
}

# 尝试安装指定版本内核：下载 → （可选 SHA256 / 自报版本比对）→ 探针配置
# check → 独立实例冒烟（起活 + clash api 响应）→ 落盘。失败返回非 0
try_install_core() {
    ver="$1"; dest_dir="$2"; files_json="$3"
    ARCH=$(uname -m)
    case "$ARCH" in x86_64) SB_ARCH="amd64" ;; aarch64) SB_ARCH="arm64" ;; *) return 1 ;; esac
    SB_SUFFIX="linux-${SB_ARCH}-glibc"
    [ "$OS" = "alpine" ] && SB_SUFFIX="linux-${SB_ARCH}-musl"
    WORK_DIR=$(mktemp -d /tmp/kui-core-install.XXXXXX)
    URL="https://github.com/SagerNet/sing-box/releases/download/v${ver}/sing-box-${ver}-${SB_SUFFIX}.tar.gz"
    curl -fL --retry 2 --max-time 300 -A "$CURL_USER_AGENT" -o "$WORK_DIR/core.tgz" "$URL" || { rm -rf "$WORK_DIR"; return 1; }
    EXPECTED_SHA=$(printf '%s' "$files_json" | python3 -c 'import json,sys;print(json.loads(sys.stdin.read()).get(sys.argv[1]) or "")' "$SB_SUFFIX" 2>/dev/null || true)
    if [ -n "$EXPECTED_SHA" ]; then
        ACTUAL_SHA=$(sha256sum "$WORK_DIR/core.tgz" | awk '{print $1}')
        [ "$ACTUAL_SHA" = "$EXPECTED_SHA" ] || { rm -rf "$WORK_DIR"; return 1; }
    fi
    tar -xzf "$WORK_DIR/core.tgz" -C "$WORK_DIR"
    CAND=$(find "$WORK_DIR" -name sing-box -type f | head -n 1)
    [ -n "$CAND" ] || { rm -rf "$WORK_DIR"; return 1; }
    chmod +x "$CAND"
    "$CAND" version >/dev/null 2>&1 || { rm -rf "$WORK_DIR"; return 1; }
    "$CAND" version 2>/dev/null | grep -q "v\?${ver} " || "$CAND" version 2>/dev/null | grep -q " ${ver}\$" || { rm -rf "$WORK_DIR"; return 1; }
    PROBE="$WORK_DIR/probe.json"
    build_probe_config "$CAND" "$PROBE" || { rm -rf "$WORK_DIR"; return 1; }
    "$CAND" check -c "$PROBE" >/dev/null 2>&1 || { rm -rf "$WORK_DIR"; return 1; }
    ( "$CAND" run -c "$PROBE" >/dev/null 2>&1 & echo $! > "$WORK_DIR/pid" )
    sleep 3
    API_ALIVE=0
    curl -s -o /dev/null --max-time 3 "http://127.0.0.1:19190/version" && API_ALIVE=1
    kill "$(cat "$WORK_DIR/pid" 2>/dev/null)" >/dev/null 2>&1 || true
    sleep 1
    [ "$API_ALIVE" = 1 ] || { rm -rf "$WORK_DIR"; return 1; }
    mkdir -p "$dest_dir"
    mv "$CAND" "$dest_dir/sing-box"
    chmod +x "$dest_dir/sing-box"
    rm -rf "$WORK_DIR"
    echo "✅ sing-box ${ver} 已通过兼容性预检（探针 8 入站 + wireguard + clash api）"
    return 0
}

# 安装内核主入口：面板 pinned/latest 优先（带兼容性预检），
# 失败回退已知可用默认版本（官方 SHA256）
install_singbox_core() {
    dest_dir="$1"
    TMP_DIR=$(mktemp -d /tmp/kui-core-meta.XXXXXX)
    TARGET=""; FILES_JSON="{}"
    if curl -fsSL --retry 2 --max-time 30 -A "$CURL_USER_AGENT" -D "$TMP_DIR/hdr" -H "Authorization: ${TOKEN}" \
        "${API_URL}/api/agent_update?ip=${VPS_IP}&component=core-latest" -o "$TMP_DIR/body" 2>/dev/null; then
        SHA=$(tr -d '\r' < "$TMP_DIR/hdr" | awk '/^[Xx]-[Cc]ore-[Ss][Hh][Aa]256:/ {print tolower($2)}' | tail -n 1)
        MAC=$(tr -d '\r' < "$TMP_DIR/hdr" | awk '/^[Xx]-[Cc]ore-[Mm][Aa][Cc]:/ {print tolower($2)}' | tail -n 1)
        ACTUAL_SHA=$(sha256sum "$TMP_DIR/body" 2>/dev/null | awk '{print $1}')
        EXPECTED_MAC=$(printf 'v1\ncore-latest\n%s\n' "$SHA" | openssl dgst -sha256 -mac HMAC -macopt "key:${TOKEN}" 2>/dev/null | awk '{print tolower($NF)}')
        if [ -n "$SHA" ] && [ "$SHA" = "$ACTUAL_SHA" ] && [ -n "$MAC" ] && [ "$MAC" = "$EXPECTED_MAC" ]; then
            TARGET=$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(d.get("pinned") or d.get("latest") or "")' "$TMP_DIR/body" 2>/dev/null || true)
            FILES_JSON=$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print(json.dumps(d.get("files") or {}))' "$TMP_DIR/body" 2>/dev/null || echo '{}')
        fi
    fi
    rm -rf "$TMP_DIR"
    if [ -n "$TARGET" ]; then
        echo "⚙️ 目标内核版本: ${TARGET}（面板下发），开始兼容性预检..."
        if try_install_core "$TARGET" "$dest_dir" "$FILES_JSON"; then
            return 0
        fi
        echo "⚠️ ${TARGET} 兼容性预检未通过，回退默认版本..."
    else
        echo "⚠️ 未能获取面板内核版本信息，使用默认版本..."
    fi
    download_singbox "$dest_dir"
}

# 拉取 Agent 组件到指定目录
fetch_component() {
    component="$1"; dest="$2"; temp="${dest}.download"; headers="${dest}.headers"
    curl -fsSL --retry 3 --retry-delay 2 -A "$CURL_USER_AGENT" -D "$headers" -H "Authorization: ${TOKEN}" \
        "${API_URL}/api/agent_update?ip=${VPS_IP}&component=${component}" -o "$temp"
    verify_agent_manifest "$component" "$temp" "$headers" || { echo "❌ ${component} 更新清单校验失败"; exit 1; }
    python3 -m py_compile "$temp"
    mv "$temp" "$dest"
    rm -f "$headers"
    chmod 700 "$dest"
}

apply_sysctl_tune() {
    if [ "$OS" = "alpine" ]; then
        modprobe -q xt_conntrack 2>/dev/null || true
        sysctl -w net.netfilter.nf_conntrack_max=1048576 >/dev/null 2>&1 || true
    else
        cat > /etc/sysctl.d/99-kui-optimize.conf <<'SYSCTL'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.ipv4.tcp_rmem = 4096 87380 67108864
net.ipv4.tcp_wmem = 4096 65536 67108864
net.core.rmem_max = 67108864
net.core.wmem_max = 67108864
net.core.netdev_max_backlog = 5000
net.netfilter.nf_conntrack_max = 1048576
net.netfilter.nf_conntrack_udp_timeout = 60
net.netfilter.nf_conntrack_tcp_timeout_established = 7200
net.netfilter.nf_conntrack_tcp_timeout_time_wait = 30
SYSCTL
        sysctl --system >/dev/null 2>&1 || echo "⚠️ 部分内核参数无法应用，继续安装。"
    fi
}

# ==========================================
# 用户级安装（--user-phase，非 root）
# ==========================================
if [ "$USER_PHASE" = 1 ]; then
    export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    [ "$(id -u)" != "0" ] || { echo "❌ --user-phase 必须以非 root 用户执行"; exit 1; }
    if [ ! -d /run/systemd/system ]; then
        echo "❌ 用户级安装需要 systemd（Alpine 请使用 --legacy root 安装）"; exit 1
    fi
    systemctl --user show-environment >/dev/null 2>&1 || { echo "❌ systemctl --user 不可用（检查 linger 是否已启用）"; exit 1; }

    KUI_HOME="$HOME/.kui"
    INSTALL_SUCCESS=0
    BACKUP_DIR=$(mktemp -d /tmp/kui-user-backup.XXXXXX)
    chmod 700 "$BACKUP_DIR"
    if [ -d "$KUI_HOME" ]; then
        tar -czf "$BACKUP_DIR/kui-home.tgz" -C "$HOME" .kui
    fi

    rollback_user_install() {
        status=$?
        if [ "$INSTALL_SUCCESS" -ne 1 ]; then
            echo "❌ 安装未完成，正在恢复上一个可用版本..."
            systemctl --user stop kui-agent sing-box >/dev/null 2>&1 || true
            rm -rf "$KUI_HOME"
            [ ! -f "$BACKUP_DIR/kui-home.tgz" ] || tar -xzf "$BACKUP_DIR/kui-home.tgz" -C "$HOME"
            systemctl --user daemon-reload >/dev/null 2>&1 || true
            systemctl --user start kui-agent sing-box >/dev/null 2>&1 || true
        fi
        rm -rf "$BACKUP_DIR"
        exit "$status"
    }
    trap rollback_user_install EXIT INT TERM

    echo "=========================================="
    echo " 🚀 KUI Agent 用户级安装启动中..."
    echo " 💻 目标系统: ${OS} | 安装目录: ${KUI_HOME}"
    echo "=========================================="

    echo "[1/6] 📦 部署 Sing-box 代理核心（用户目录）..."
    install_singbox_core "$KUI_HOME/bin"

    echo "[2/6] 📂 初始化工作目录与配置..."
    mkdir -p "$KUI_HOME" "$KUI_HOME/sing-box" "$HOME/.config/systemd/user"
    # 保留重装前的流量/WARP 状态
    if [ -f "$BACKUP_DIR/kui-home.tgz" ]; then
        for state_file in warp.json egress-state.json traffic-state.json; do
            tar -xOf "$BACKUP_DIR/kui-home.tgz" ".kui/$state_file" > "$KUI_HOME/$state_file" 2>/dev/null || rm -f "$KUI_HOME/$state_file"
            [ ! -f "$KUI_HOME/$state_file" ] || chmod 600 "$KUI_HOME/$state_file"
        done
    fi
    API_URL="$API_URL" VPS_IP="$VPS_IP" TOKEN="$TOKEN" KUI_HOME="$KUI_HOME" python3 -c 'import json, os; json.dump({"api_url": os.environ["API_URL"] + "/api/config", "report_url": os.environ["API_URL"] + "/api/report", "ip": os.environ["VPS_IP"], "token": os.environ["TOKEN"], "proxy_api": ""}, open(os.path.join(os.environ["KUI_HOME"], "config.json"), "w"))'
    chmod 600 "$KUI_HOME/config.json"

    echo "[3/6] ⬇️ 拉取最新版 Agent 执行器..."
    fetch_component agent "$KUI_HOME/agent.py"
    fetch_component realtime-client "$KUI_HOME/realtime_client.py"

    cat > "$KUI_HOME/run-agent.sh" <<'EOF'
#!/bin/sh
set -u
KUI_HOME="$HOME/.kui"
while true; do
    /usr/bin/python3 "$KUI_HOME/agent.py"
    status=$?
    if [ -f "$KUI_HOME/.update-pending" ]; then
        echo "[launcher] 新版本启动失败，恢复 last-good 组件" >&2
        [ ! -f "$KUI_HOME/agent.py.last-good" ] || cp -f "$KUI_HOME/agent.py.last-good" "$KUI_HOME/agent.py"
        [ ! -f "$KUI_HOME/realtime_client.py.last-good" ] || cp -f "$KUI_HOME/realtime_client.py.last-good" "$KUI_HOME/realtime_client.py"
        rm -f "$KUI_HOME/.update-pending"
        continue
    fi
    exit "$status"
done
EOF
    chmod 700 "$KUI_HOME/run-agent.sh"

    echo "[4/6] 🛡️ 注册用户级 systemd 服务..."
    cat > "$HOME/.config/systemd/user/kui-agent.service" <<EOF
[Unit]
Description=KUI Serverless Agent (user)
After=network.target

[Service]
Type=simple
Environment=KUI_USER_MODE=1
Environment=KUI_CONF_FILE=%h/.kui/config.json
Environment=KUI_SINGBOX_CONF=%h/.kui/sing-box/config.json
Environment=KUI_CORE_BINARY=%h/.kui/bin/sing-box
ExecStart=%h/.kui/run-agent.sh
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
EOF
    cat > "$HOME/.config/systemd/user/sing-box.service" <<EOF
[Unit]
Description=Sing-box Proxy Service (user)
After=network.target

[Service]
Type=simple
Environment=KUI_USER_MODE=1
Environment=KUI_SINGBOX_CONF=%h/.kui/sing-box/config.json
ExecStart=%h/.kui/bin/sing-box run -c %h/.kui/sing-box/config.json
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
EOF
    systemctl --user daemon-reload
    systemctl --user enable kui-agent sing-box

    echo "[5/6] 🧰 部署管理脚本 kui-mgmt.sh..."
    MGMT_TEMP="$KUI_HOME/bin/kui-mgmt.sh.download"; MGMT_HEADERS="$KUI_HOME/bin/kui-mgmt.sh.headers"
    curl -fsSL --retry 3 --retry-delay 2 -A "$CURL_USER_AGENT" -D "$MGMT_HEADERS" -H "Authorization: ${TOKEN}" \
        "${API_URL}/api/agent_update?ip=${VPS_IP}&component=mgmt" -o "$MGMT_TEMP"
    verify_agent_manifest mgmt "$MGMT_TEMP" "$MGMT_HEADERS" || { echo "❌ kui-mgmt.sh 更新清单校验失败"; exit 1; }
    sh -n "$MGMT_TEMP"
    mv "$MGMT_TEMP" "$KUI_HOME/bin/kui-mgmt.sh"
    rm -f "$MGMT_HEADERS"
    chmod 700 "$KUI_HOME/bin/kui-mgmt.sh"

    echo "[6/6] 🚀 启动服务..."
    systemctl --user start kui-agent

    INSTALL_SUCCESS=1
    rm -rf "$BACKUP_DIR"
    trap - EXIT INT TERM

    echo "=========================================="
    echo " 🎉 KUI 用户级部署成功！"
    echo " 节点 IP: ${VPS_IP}"
    echo " 安装目录: ${KUI_HOME}（宿主机其余位置零写入）"
    echo " 管理命令: ${KUI_HOME}/bin/kui-mgmt.sh status"
    echo " 卸载命令: ${KUI_HOME}/bin/kui-mgmt.sh uninstall"
    echo " 注: 住宅代理模块需 root 服务，未随用户级安装部署"
    echo "=========================================="
    exit 0
fi

# ==========================================
# root 阶段
# ==========================================
[ "$(id -u)" = "0" ] || { echo "❌ 请以 root 运行安装（用户级安装由脚本自动降权，无需手动 su）"; exit 1; }

if [ "$OS" != "alpine" ] && [ "$LEGACY" != "1" ] && [ -d /run/systemd/system ] && [ "$(cat /proc/1/comm 2>/dev/null || true)" = "systemd" ]; then
    echo "=========================================="
    echo " 🔧 root 阶段: 依赖 + 专用用户 + 内核调优"
    echo "=========================================="
    echo "[R1/4] 📦 安装运行依赖..."
    apt-get update -y >/dev/null 2>&1 || apt-get update -y || echo "⚠️ apt-get update 失败，尝试使用现有缓存。"
    apt-get install -y python3 python3-websocket curl openssl tar bash coreutils iproute2 iputils-ping

    echo "[R2/4] 👤 创建专用用户 ${KUI_USER}..."
    if ! id "$KUI_USER" >/dev/null 2>&1; then
        useradd -m -s /bin/bash "$KUI_USER"
    fi
    loginctl enable-linger "$KUI_USER" 2>/dev/null || echo "⚠️ enable-linger 失败，用户服务可能不随机自启"
    USER_UID=$(id -u "$KUI_USER")
    systemctl start "user@${USER_UID}" 2>/dev/null || true
    sleep 1

    echo "[R3/4] ⚙️ 网络内核调优（BBR / QUIC / conntrack）..."
    if [ "$NO_TUNE" = 1 ]; then
        echo "    已按 --no-tune 跳过。"
    else
        apply_sysctl_tune
    fi

    echo "[R4/4] ⬇️ 降权到 ${KUI_USER} 执行用户级安装..."
    INSTALLER_COPY="/home/${KUI_USER}/.kui-install-user-phase.sh"
    cp "$0" "$INSTALLER_COPY"
    chown "${KUI_USER}:${KUI_USER}" "$INSTALLER_COPY"
    chmod 700 "$INSTALLER_COPY"
    PHASE_ARGS="--user-phase --api \"${API_URL}\" --ip \"${VPS_IP}\" --token \"${TOKEN}\""
    [ -z "$PROXY_API_URL" ] || PHASE_ARGS="${PHASE_ARGS} --proxy-api \"${PROXY_API_URL}\""
    PHASE_STATUS=0
    su -l "$KUI_USER" -c "sh ${INSTALLER_COPY} ${PHASE_ARGS}" || PHASE_STATUS=$?
    rm -f "$INSTALLER_COPY"
    echo "=========================================="
    echo " 🎉 KUI 用户级部署完成（用户: ${KUI_USER}）"
    echo " 管理命令: /home/${KUI_USER}/.kui/bin/kui-mgmt.sh status"
    echo " 卸载命令: /home/${KUI_USER}/.kui/bin/kui-mgmt.sh uninstall"
    echo "=========================================="
    exit "$PHASE_STATUS"
fi

# ==========================================
# Legacy root 安装（Alpine / --legacy / 无 systemd）
# ==========================================
if [ "$LEGACY" = 1 ]; then
    echo "ℹ️ 按参数使用 legacy root 全量安装。"
elif [ "$OS" = "alpine" ]; then
    echo "ℹ️ Alpine 无 systemd 用户服务，使用 legacy root 全量安装。"
fi

detect_init_system() {
    if [ -d /run/systemd/system ] && [ "$(cat /proc/1/comm 2>/dev/null || true)" = "systemd" ] && command -v systemctl >/dev/null 2>&1; then echo systemd
    elif [ -x /sbin/openrc-run ] && command -v rc-service >/dev/null 2>&1; then echo openrc
    else echo none; fi
}
INIT_SYS=$(detect_init_system)
[ "$INIT_SYS" != none ] || { echo "❌ 需要正在运行的 systemd 或 OpenRC"; exit 1; }

INSTALL_SUCCESS=0
BACKUP_DIR=$(mktemp -d /tmp/kui-install-backup.XXXXXX)
chmod 700 "$BACKUP_DIR"
BACKUP_ITEMS=""
for item in opt/kui etc/sing-box usr/bin/sing-box etc/systemd/system/kui-agent.service etc/systemd/system/sing-box.service etc/init.d/kui-agent etc/init.d/sing-box opt/proxy_lite etc/proxy-lite etc/systemd/system/proxy-lite.service etc/init.d/proxy-lite etc/conf.d/proxy-lite; do
    [ ! -e "/$item" ] || BACKUP_ITEMS="$BACKUP_ITEMS $item"
done
[ -z "$BACKUP_ITEMS" ] || tar -C / -czf "$BACKUP_DIR/system.tgz" $BACKUP_ITEMS

rollback_install() {
    status=$?
    if [ "$INSTALL_SUCCESS" -ne 1 ]; then
        echo "❌ 安装未完成，正在恢复上一个可用版本..."
        if [ "$INIT_SYS" = "openrc" ]; then rc-service kui-agent stop >/dev/null 2>&1 || true; rc-service sing-box stop >/dev/null 2>&1 || true; rc-service proxy-lite stop >/dev/null 2>&1 || true
        else systemctl stop kui-agent sing-box proxy-lite >/dev/null 2>&1 || true; fi
        rm -rf /opt/kui /etc/sing-box /opt/proxy_lite /etc/proxy-lite
        rm -f /usr/bin/sing-box /etc/systemd/system/kui-agent.service /etc/systemd/system/sing-box.service /etc/systemd/system/proxy-lite.service /etc/init.d/kui-agent /etc/init.d/sing-box /etc/init.d/proxy-lite /etc/conf.d/proxy-lite
        [ ! -f "$BACKUP_DIR/system.tgz" ] || tar -C / -xzf "$BACKUP_DIR/system.tgz"
        if [ "$INIT_SYS" = "openrc" ]; then rc-service kui-agent start >/dev/null 2>&1 || true; rc-service sing-box start >/dev/null 2>&1 || true; rc-service proxy-lite start >/dev/null 2>&1 || true
        else systemctl daemon-reload >/dev/null 2>&1 || true; systemctl start kui-agent sing-box proxy-lite >/dev/null 2>&1 || true; fi
    fi
    rm -rf "$BACKUP_DIR"
    exit "$status"
}
trap rollback_install EXIT INT TERM

echo "=========================================="
echo " 🚀 KUI Agent 智能安装启动中..."
echo " 💻 目标系统: ${OS}"
echo "=========================================="

echo "[1/7] 🧹 正在清理历史残留..."
if [ "$INIT_SYS" = "openrc" ]; then
    rc-service kui-agent stop >/dev/null 2>&1 || true
    rc-service sing-box stop >/dev/null 2>&1 || true
    rc-update del kui-agent default >/dev/null 2>&1 || true
    rc-update del sing-box default >/dev/null 2>&1 || true
    rm -f /etc/init.d/kui-agent /etc/init.d/sing-box
else
    systemctl stop kui-agent >/dev/null 2>&1 || true
    systemctl stop sing-box >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/kui-agent.service
    systemctl daemon-reload >/dev/null 2>&1 || true
fi
rm -rf /opt/kui /etc/sing-box/config.json

echo "[2/7] ⚡ 保留系统现有软件源..."
if [ "$INIT_SYS" = "openrc" ]; then
    :
else
    :
fi

echo "[3/7] 📦 正在安装底层网络依赖..."
ALIYUN_OK=0
if [ "$INIT_SYS" = "openrc" ]; then
    apk update || echo "⚠️ apk update 失败，尝试使用现有缓存安装。"
    apk add python3 py3-websocket-client curl openssl iptables coreutils bash tar libc6-compat gcompat iproute2
else
    if apt-get update -y >/tmp/kui_apt_update.log 2>&1; then
        cat /tmp/kui_apt_update.log
        ALIYUN_OK=1
    else
        cat /tmp/kui_apt_update.log
        echo "⚠️  aliyun 源 apt-get update 失败，回滚到原 sources.list..."
        if [ -f /etc/apt/sources.list.bak ]; then
            mv /etc/apt/sources.list.bak /etc/apt/sources.list
            apt-get update -y || echo "❌ 原 sources.list 也无法更新，请手动检查网络/源配置。"
        else
            echo "❌ 无备份可回滚，请手动修复 /etc/apt/sources.list 或更换镜像源后重试。"
        fi
        exit 1
    fi
    apt-get install -y python3 python3-websocket curl openssl iptables coreutils bash tar iproute2 iputils-ping
fi

echo "[4/7] ⚙️ 部署 Sing-box 代理核心..."
rm -f /usr/bin/sing-box
install_singbox_core "/usr/bin"

echo "[4.5/7] ⚙️ 正在应用网络内核调优（BBR / QUIC / conntrack）..."
apply_sysctl_tune

echo "[5/7] 📂 初始化 KUI 工作目录与环境..."
mkdir -p /opt/kui /etc/sing-box
if [ -f "$BACKUP_DIR/system.tgz" ]; then
    for state_file in warp.json egress-state.json traffic-state.json; do
        tar -xOf "$BACKUP_DIR/system.tgz" "opt/kui/$state_file" > "/opt/kui/$state_file" 2>/dev/null || rm -f "/opt/kui/$state_file"
        [ ! -f "/opt/kui/$state_file" ] || chmod 600 "/opt/kui/$state_file"
    done
fi

API_URL="$API_URL" VPS_IP="$VPS_IP" TOKEN="$TOKEN" PROXY_API_URL="${PROXY_API_URL:-}" python3 -c 'import json, os; json.dump({"api_url": os.environ["API_URL"] + "/api/config", "report_url": os.environ["API_URL"] + "/api/report", "ip": os.environ["VPS_IP"], "token": os.environ["TOKEN"], "proxy_api": os.environ["PROXY_API_URL"]}, open("/opt/kui/config.json", "w"))'
chmod 600 /opt/kui/config.json

echo "正在拉取最新版 Agent 执行器..."
fetch_component agent /opt/kui/agent.py
fetch_component realtime-client /opt/kui/realtime_client.py

cat > /opt/kui/run-agent.sh <<'EOF'
#!/bin/sh
set -u
while true; do
    /usr/bin/python3 /opt/kui/agent.py
    status=$?
    if [ -f /opt/kui/.update-pending ]; then
        echo "[launcher] 新版本启动失败，恢复 last-good 组件" >&2
        [ ! -f /opt/kui/agent.py.last-good ] || cp -f /opt/kui/agent.py.last-good /opt/kui/agent.py
        [ ! -f /opt/kui/realtime_client.py.last-good ] || cp -f /opt/kui/realtime_client.py.last-good /opt/kui/realtime_client.py
        rm -f /opt/kui/.update-pending
        continue
    fi
    exit "$status"
done
EOF
chmod 700 /opt/kui/run-agent.sh

echo "[6/7] 🛡️ 智能注册底层守护进程并启动..."
if [ "$OS" = "alpine" ]; then
    cat > /etc/init.d/kui-agent <<EOF
#!/sbin/openrc-run
description="KUI Serverless Agent"
command="/opt/kui/run-agent.sh"
command_args=""
command_background="yes"
pidfile="/run/kui-agent.pid"
output_log="/var/log/kui-agent.log"
error_log="/var/log/kui-agent.log"
depend() { need net; }
EOF
    cat > /etc/init.d/sing-box <<EOF
#!/sbin/openrc-run
description="Sing-box Proxy Service"
command="/usr/bin/sing-box"
command_args="run -c /etc/sing-box/config.json"
command_background="yes"
pidfile="/run/sing-box.pid"
output_log="/var/log/sing-box.log"
error_log="/var/log/sing-box.log"
depend() { need net; after kui-agent; }
EOF
    chmod +x /etc/init.d/kui-agent /etc/init.d/sing-box
    rc-update add kui-agent default
    rc-update add sing-box default
    rc-service kui-agent start
else
    cat > /etc/systemd/system/kui-agent.service <<EOF
[Unit]
Description=KUI Serverless Agent
After=network.target

[Service]
Type=simple
ExecStart=/opt/kui/run-agent.sh
Restart=always
RestartSec=5
User=root

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable kui-agent
    if command -v sing-box >/dev/null 2>&1; then
        if [ ! -f /etc/systemd/system/sing-box.service ]; then
            cat > /etc/systemd/system/sing-box.service <<EOF
[Unit]
Description=Sing-box Proxy Service
After=network.target

[Service]
Type=simple
ExecStart=/usr/bin/sing-box run -c /etc/sing-box/config.json
Restart=always
RestartSec=5
User=root

[Install]
WantedBy=multi-user.target
EOF
            systemctl daemon-reload
        fi
        systemctl enable sing-box
    fi
    systemctl start kui-agent
fi

echo "[7/7] 🌐 部署住宅 IP 主备双隧道代理..."
PROXY_INSTALLER_URL="${API_URL}/api/agent_update?ip=${VPS_IP}&component=proxy-installer"
PROXY_INSTALLER_TEMP="/opt/kui/residential-proxy.sh.download"; PROXY_INSTALLER_HEADERS="/opt/kui/residential-proxy.sh.headers"
cleanup_proxy_installer() { rm -f "$PROXY_INSTALLER_TEMP" "$PROXY_INSTALLER_HEADERS"; }
curl -fsSL --retry 3 --retry-delay 2 -A "$CURL_USER_AGENT" -D "$PROXY_INSTALLER_HEADERS" -H "Authorization: ${TOKEN}" "$PROXY_INSTALLER_URL" -o "$PROXY_INSTALLER_TEMP"
verify_agent_manifest proxy-installer "$PROXY_INSTALLER_TEMP" "$PROXY_INSTALLER_HEADERS" || { echo "❌ residential-proxy.sh 更新清单校验失败"; exit 1; }
bash -n "$PROXY_INSTALLER_TEMP"
chmod 700 "$PROXY_INSTALLER_TEMP"
bash "$PROXY_INSTALLER_TEMP" --domain "$API_URL" --controller "${PROXY_API_URL:-$API_URL}" --ip "$VPS_IP" --token "$TOKEN"
cleanup_proxy_installer
INSTALL_SUCCESS=1
rm -rf "$BACKUP_DIR"
trap - EXIT INT TERM

echo "=========================================="
echo " 🎉 KUI + 住宅 IP 双隧道代理部署成功！"
echo " 节点 IP: ${VPS_IP}"
echo " 系统架构: ${OS}"
echo "=========================================="
