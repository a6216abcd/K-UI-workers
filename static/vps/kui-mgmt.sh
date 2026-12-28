#!/bin/sh
# ==========================================
# KUI 节点生命周期管理脚本
# 用法: kui-mgmt.sh <命令>
#   status                    服务与内核版本状态
#   logs [unit]               跟踪日志 (默认 kui-agent)
#   restart|stop|start [unit] 服务管理 (unit: kui-agent | sing-box)
#   update agent              手动升级 Agent 组件
#   update core [--force]     手动升级 sing-box 内核（跟随面板 core-manifest）
#   rollback agent|core       回滚到 .last-good 版本
#   uninstall                 卸载本节点上的 KUI（用户级：文件全在 $HOME/.kui）
# ==========================================
set -u

# ---------- 自动探测安装模式 ----------
USER_MODE=0
if [ -f "$HOME/.kui/config.json" ]; then
    KUI_HOME="$HOME/.kui"; USER_MODE=1
elif [ -f /opt/kui/config.json ]; then
    KUI_HOME=/opt/kui
else
    echo "❌ 未找到 KUI 安装 ($HOME/.kui/config.json 或 /opt/kui/config.json)"; exit 1
fi

CONF="$KUI_HOME/config.json"
if [ "$USER_MODE" = 1 ]; then
    SB_CONF="$KUI_HOME/sing-box/config.json"
    CORE_BIN="$KUI_HOME/bin/sing-box"
    SB_DIR="$KUI_HOME/sing-box"
    AGENT_PY="$KUI_HOME/agent.py"
else
    SB_CONF="/etc/sing-box/config.json"
    CORE_BIN="/usr/bin/sing-box"
    SB_DIR="/etc/sing-box"
    AGENT_PY="$KUI_HOME/agent.py"
fi

# 从 config.json 读 token / api 地址
API_URL=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["api_url"])' "$CONF" 2>/dev/null) || { echo "❌ 无法读取 $CONF"; exit 1; }
TOKEN=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["token"])' "$CONF" 2>/dev/null) || exit 1
VPS_IP=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["ip"])' "$CONF" 2>/dev/null) || exit 1
BASE_URL=$(printf '%s' "$API_URL" | sed 's|/api/config$||')

# ---------- 服务管理封装 ----------
_is_alpine() { [ -f /etc/alpine-release ]; }
svc() {
    unit="$1"; action="$2"
    if [ "$USER_MODE" = 1 ]; then
        export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
        systemctl --user "$action" "$unit"
    elif _is_alpine; then
        case "$action" in
            is-active) rc-service "$unit" status ;;
            restart|start|stop) rc-service "$unit" "$action" ;;
            enable) rc-update add "$unit" default ;;
            disable) rc-update del "$unit" default ;;
        esac
    else
        systemctl "$action" "$unit"
    fi
}

get_config_json() { python3 -c 'import json,sys;print(json.dumps(json.load(open(sys.argv[1]))))' "$CONF" 2>/dev/null; }

# ---------- 组件清单校验（与 kui.sh 一致） ----------
verify_manifest() {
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

update_component() {
    component="$1"; target="$2"
    temp="$target.download"; headers="$target.headers"
    curl -fsSL --retry 3 --retry-delay 2 -A "Mozilla/5.0" -D "$headers" -H "Authorization: ${TOKEN}" \
        "${BASE_URL}/api/agent_update?ip=${VPS_IP}&component=${component}" -o "$temp" || { echo "❌ 下载失败"; rm -f "$temp" "$headers"; return 1; }
    verify_manifest "$component" "$temp" "$headers" || { echo "❌ 清单校验失败"; rm -f "$temp" "$headers"; return 1; }
    if [ "${component%.py}" != "$component" ] || [ "$component" = "agent" ] || [ "$component" = "realtime-client" ]; then
        python3 -m py_compile "$temp" || { echo "❌ 编译检查失败"; rm -f "$temp" "$headers"; return 1; }
    fi
    cp -f "$target" "$target.last-good" 2>/dev/null || true
    mv -f "$temp" "$target"; chmod 700 "$target"; rm -f "$headers"
    echo "✅ $component 已更新"
}

cmd_status() {
    echo "=== 模式: $([ "$USER_MODE" = 1 ] && echo 用户级 || echo root) | 安装目录: $KUI_HOME"
    echo "=== 内核: $(python3 "$AGENT_PY" --core-status 2>/dev/null || echo '查询失败')"
    echo "=== kui-agent: $(svc kui-agent is-active >/dev/null 2>&1 && echo 运行中 || echo 未运行)"
    echo "=== sing-box: $(svc sing-box is-active >/dev/null 2>&1 && echo 运行中 || echo 未运行)"
}

cmd_logs() {
    unit="${1:-kui-agent}"
    if [ "$USER_MODE" = 1 ]; then
        export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
        journalctl --user -u "$unit" -f --no-hostname
    elif _is_alpine; then
        tail -f /var/log/kui-agent.log /var/log/sing-box.log 2>/dev/null
    else
        journalctl -u "$unit" -f --no-hostname
    fi
}

cmd_update() {
    what="${1:-}"
    case "$what" in
        agent)
            update_component agent "$AGENT_PY" || exit 1
            update_component realtime-client "$KUI_HOME/realtime_client.py" || true
            svc kui-agent restart && echo "✅ kui-agent 已重启" || exit 1
            ;;
        core)
            shift
            python3 "$AGENT_PY" --update-core "$@" || exit 1
            ;;
        *) echo "用法: kui-mgmt.sh update agent|core [--force]"; exit 1 ;;
    esac
}

cmd_rollback() {
    what="${1:-}"
    case "$what" in
        agent)
            [ -f "$AGENT_PY.last-good" ] || { echo "❌ 无 .last-good 备份"; exit 1; }
            cp -f "$AGENT_PY.last-good" "$AGENT_PY"; svc kui-agent restart && echo "✅ agent 已回滚"
            ;;
        core)
            [ -f "$CORE_BIN.last-good" ] || { echo "❌ 无 .last-good 备份"; exit 1; }
            cp -f "$CORE_BIN.last-good" "$CORE_BIN"; chmod 755 "$CORE_BIN"
            setcap cap_net_bind_service+ep "$CORE_BIN" 2>/dev/null || true
            rm -f "$KUI_HOME/.core-version"
            svc sing-box restart && echo "✅ 内核已回滚" || { echo "❌ 重启失败，请查看日志"; exit 1; }
            ;;
        *) echo "用法: kui-mgmt.sh rollback agent|core"; exit 1 ;;
    esac
}

cmd_uninstall() {
    svc kui-agent stop 2>/dev/null; svc sing-box stop 2>/dev/null
    if [ "$USER_MODE" = 1 ]; then
        export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
        systemctl --user disable kui-agent sing-box 2>/dev/null
        rm -f "$HOME/.config/systemd/user/kui-agent.service" "$HOME/.config/systemd/user/sing-box.service"
        systemctl --user daemon-reload 2>/dev/null
        rm -rf "$KUI_HOME"
        echo "✅ 用户级 KUI 已卸载（文件仅存在于 $HOME 内）"
        echo "如需彻底清理账号与开机自启，请 root 执行:"
        echo "  loginctl disable-linger $(whoami) && userdel -r $(whoami)"
    else
        systemctl stop kui-agent sing-box 2>/dev/null || rc-service kui-agent stop 2>/dev/null || true
        systemctl disable kui-agent sing-box 2>/dev/null || rc-update del kui-agent default 2>/dev/null || true
        rm -rf /opt/kui /etc/sing-box /opt/proxy_lite /etc/proxy-lite
        rm -f /usr/bin/sing-box /etc/systemd/system/kui-agent.service /etc/systemd/system/sing-box.service /etc/init.d/kui-agent /etc/init.d/sing-box
        [ -f /etc/sysctl.d/99-kui-optimize.conf ] && rm -f /etc/sysctl.d/99-kui-optimize.conf
        systemctl daemon-reload 2>/dev/null || true
        echo "✅ root 级 KUI 已卸载"
    fi
}

cmd_service() {
    action="$1"; unit="${2:-kui-agent}"
    case "$action" in restart|stop|start) ;; *) echo "用法: kui-mgmt.sh restart|stop|start [kui-agent|sing-box]"; exit 1 ;; esac
    svc "$unit" "$action"
}

case "${1:-}" in
    status) cmd_status ;;
    logs) shift; cmd_logs "$@" ;;
    update) shift; cmd_update "$@" ;;
    rollback) shift; cmd_rollback "$@" ;;
    uninstall) cmd_uninstall ;;
    restart|stop|start) cmd_service "$@" ;;
    *) grep '^#   ' "$0" | sed 's/^#   //'; exit 1 ;;
esac
