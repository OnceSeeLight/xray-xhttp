#!/usr/bin/env bash
set -euo pipefail
XRAY=/usr/local/bin/xray; CONF=/usr/local/etc/xray/config.json
[[ $EUID -eq 0 ]] || { echo '请用 root 运行'; exit 1; }
if [[ ! -x "$XRAY" ]]; then
    echo '未检测到 Xray。'
    read -r -p '是否现在安装 Xray？[Y/n]: ' INSTALL_XRAY
    case "${INSTALL_XRAY,,}" in
        ''|y|yes)
            command -v curl >/dev/null 2>&1 || { echo '缺少 curl，请先安装 curl 后重试。'; exit 1; }
            INSTALLER=$(mktemp)
            trap 'rm -f "$INSTALLER"' EXIT
            echo '正在下载 Xray 官方安装脚本……'
            curl -fsSL --connect-timeout 10 --max-time 120 https://github.com/XTLS/Xray-install/raw/main/install-release.sh -o "$INSTALLER" || { echo '下载 Xray 安装脚本失败，请检查网络后重试。'; exit 1; }
            echo '正在安装 Xray……'
            bash "$INSTALLER" install || { echo 'Xray 安装失败，请检查上方错误信息。'; exit 1; }
            rm -f "$INSTALLER"
            trap - EXIT
            [[ -x "$XRAY" ]] || { echo "安装完成但未找到可执行文件：$XRAY"; exit 1; }
            echo 'Xray 安装并验证成功。'
            ;;
        *)
            echo '已取消安装，脚本退出。'
            exit 0
            ;;
    esac
fi
ask(){ local p="$1" d="${2-}" v; if [[ -n "$d" ]]; then read -r -p "$p [$d]: " v; printf '%s' "${v:-$d}"; else read -r -p "$p: " v; printf '%s' "$v"; fi; }
choose(){ local c; while :; do read -r -p "$1 [1=自动生成, 2=手动输入] (默认1): " c; c="${c:-1}"; case "$c" in 1|2) printf '%s' "$c"; return;; *) echo '请输入 1 或 2';; esac; done; }
valid_domain(){ [[ -n "$1" && "$1" != *:* && "$1" =~ ^[A-Za-z0-9.-]+$ ]] || { echo '域名格式无效'; exit 1; }; }
install_config(){ install -o root -g xray -m 0640 "$1" "$CONF"; }
HAS_REALITY=0
if [[ -s "$CONF" ]] && python3 - "$CONF" <<'PY'
import json,sys
try:
 c=json.load(open(sys.argv[1])); r=c['inbounds'][0]['streamSettings']['realitySettings']; assert r['privateKey'] and r['shortIds'] and c['inbounds'][0]['settings']['clients'][0]['id']
except Exception: sys.exit(1)
PY
then HAS_REALITY=1; fi
MODE=2
if [[ $HAS_REALITY == 1 ]]; then echo '1) 只修改伪装域名（保留 UUID/密钥/Short ID/端口）'; echo '2) 全部重新生成'; read -r -p '选择 [1/2] (默认1): ' MODE; MODE="${MODE:-1}"; else echo '未发现有效 Reality 配置，将进入全量生成。'; fi
if [[ "$MODE" == 1 && $HAS_REALITY == 1 ]]; then
 DOMAIN="$(ask '新的伪装域名')"; DOMAIN="${DOMAIN#https://}"; DOMAIN="${DOMAIN#http://}"; DOMAIN="${DOMAIN%%/*}"; valid_domain "$DOMAIN"; cp -a "$CONF" "$CONF.bak.$(date +%Y%m%d-%H%M%S)"
 python3 - "$CONF" "$DOMAIN" <<'PY'
import json,sys
p,d=sys.argv[1:]; c=json.load(open(p)); r=c['inbounds'][0]['streamSettings']['realitySettings']; r['dest']=d+':443'; r['serverNames']=[d]; json.dump(c,open(p[:-5]+'.new.json','w'),indent=2)
PY
 chmod 600 "${CONF%.json}.new.json"; "$XRAY" run -test -config "${CONF%.json}.new.json"; install_config "${CONF%.json}.new.json"; rm -f "${CONF%.json}.new.json"; UUID="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["inbounds"][0]["settings"]["clients"][0]["id"])' "$CONF")"; PORT="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["inbounds"][0]["port"])' "$CONF")"; SID="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["inbounds"][0]["streamSettings"]["realitySettings"]["shortIds"][0])' "$CONF")"; PRIVATE="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["inbounds"][0]["streamSettings"]["realitySettings"]["privateKey"])' "$CONF")"; PUB="$("$XRAY" x25519 -i "$PRIVATE" | sed -n 's/^Password (PublicKey):[[:space:]]*//p')"
else
 [[ "$MODE" == 2 ]] || { echo '选择无效'; exit 1; }; echo '伪装域名将用于 SNI 和 dest=域名:443。'
 DOMAIN="$(ask '伪装域名（不含协议）' fastly.com)"; DOMAIN="${DOMAIN#https://}"; DOMAIN="${DOMAIN#http://}"; DOMAIN="${DOMAIN%%/*}"; valid_domain "$DOMAIN"; PORT="$(ask '监听端口' 8443)"; [[ "$PORT" =~ ^[0-9]+$ && "$PORT" -ge 1 && "$PORT" -le 65535 ]] || { echo '端口无效'; exit 1; }
 if [[ "$(choose UUID)" == 1 ]]; then UUID="$(cat /proc/sys/kernel/random/uuid)"; else UUID="$(ask UUID)"; fi; [[ "$UUID" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-8][0-9a-fA-F]{3}-[89aAbB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$ ]] || { echo 'UUID 格式无效'; exit 1; }
 if [[ "$(choose 'Reality 密钥对')" == 1 ]]; then KEYOUT="$("$XRAY" x25519)"; PRIVATE="$(printf '%s
' "$KEYOUT" | head -n1 | cut -d: -f2- | xargs)"; PUB="$(sed -n 's/^Password (PublicKey):[[:space:]]*//p' <<<"$KEYOUT" | head -1)"; else PRIVATE="$(ask 'Reality 服务端私钥')"; PUB="$(ask '对应客户端公钥 pbk')"; fi; [[ -n "$PRIVATE" && -n "$PUB" ]] || { echo '密钥不能为空'; exit 1; }; if [[ "$(choose 'Short ID')" == 1 ]]; then SID="$(od -An -N8 -tx1 /dev/urandom | tr -d ' 
')"; else SID="$(ask 'Short ID（hex，偶数长度）')"; fi; [[ "$SID" =~ ^([0-9a-fA-F]{2}){1,8}$ ]] || { echo 'Short ID 无效'; exit 1; }
 umask 077; install -d -m 0755 "$(dirname "$CONF")"; [[ ! -e "$CONF" ]] || cp -a "$CONF" "$CONF.bak.$(date +%Y%m%d-%H%M%S)"; TMP="$(mktemp --suffix=.json)"; trap 'rm -f "$TMP"' EXIT
 python3 - "$TMP" "$DOMAIN" "$PORT" "$UUID" "$PRIVATE" "$SID" <<'PY'
import json,sys
p,d,port,uid,key,sid=sys.argv[1:]; c={'log':{'loglevel':'warning'},'inbounds':[{'listen':'0.0.0.0','port':int(port),'protocol':'vless','settings':{'clients':[{'id':uid,'flow':'xtls-rprx-vision'}],'decryption':'none'},'streamSettings':{'network':'tcp','security':'reality','realitySettings':{'show':False,'dest':d+':443','serverNames':[d],'privateKey':key,'shortIds':[sid]}}}],'outbounds':[{'protocol':'freedom'}]}; json.dump(c,open(p,'w'),indent=2)
PY
 chmod 600 "$TMP"; "$XRAY" run -test -config "$TMP"; install_config "$TMP"
fi
ADDRESS="$(curl -4fsS --max-time 8 https://api.ipify.org 2>/dev/null || true)"; if [[ -z "$ADDRESS" ]]; then ADDRESS="$(curl -4fsS --max-time 8 https://ifconfig.me/ip 2>/dev/null || true)"; fi
[[ "$ADDRESS" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || { echo '无法自动获取本机公网 IPv4'; exit 1; }
LINK="vless://${UUID}@${ADDRESS}:${PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${DOMAIN}&fp=chrome&pbk=${PUB}&sid=${SID}&type=tcp&headerType=none#Xray-Reality"
printf '
配置校验通过。公网 IP：%s
v2rayN 链接：
%s
' "$ADDRESS" "$LINK"
if ! systemctl enable xray; then
    echo '设置 Xray 开机自动启动失败。'
    exit 1
fi
if ! systemctl restart xray; then
    echo 'Xray 重启失败，最近日志如下：'
    journalctl -u xray -n 30 --no-pager
    exit 1
fi
if systemctl is-active --quiet xray; then
    echo 'Xray 已重启并运行：active；已设置开机自动启动。'
else
    echo 'Xray 重启后未处于 active 状态，最近日志如下：'
    journalctl -u xray -n 30 --no-pager
    exit 1
fi
