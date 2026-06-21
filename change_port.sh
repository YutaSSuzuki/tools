#!/bin/bash
set -euo pipefail

if [ $# -ne 1 ]; then
  echo "使い方: sudo $0 <新しいSSHポート>"
  exit 1
fi

NEW_PORT="$1"
SSHD_CONFIG="/etc/ssh/sshd_config"

if [ "$EUID" -ne 0 ]; then
  echo "sudoで実行してください"
  exit 1
fi

# ポート番号チェック
if ! [[ "$NEW_PORT" =~ ^[0-9]+$ ]]; then
  echo "ポート番号は数値で指定してください"
  exit 1
fi

if [ "$NEW_PORT" -lt 1024 ] || [ "$NEW_PORT" -gt 65535 ]; then
  echo "ポート番号は1024〜65535を指定してください"
  exit 1
fi

# バックアップ
BACKUP="${SSHD_CONFIG}.bak.$(date +%Y%m%d_%H%M%S)"
cp "$SSHD_CONFIG" "$BACKUP"

rollback() {
  echo "ロールバックします: $BACKUP"
  cp "$BACKUP" "$SSHD_CONFIG"

  if ! sshd -t; then
    echo "重大: バックアップ復元後もsshd設定が不正です" >&2
    return 1
  fi

  systemctl daemon-reload

  if systemctl is-active --quiet ssh.socket || systemctl is-enabled --quiet ssh.socket; then
    systemctl restart ssh.socket
    systemctl restart ssh.service
  else
    systemctl restart ssh.service
  fi
}

set_sshd_option() {
  local key="$1"
  local value="$2"

  if grep -qE "^[#[:space:]]*${key}[[:space:]]+" "$SSHD_CONFIG"; then
    sed -i -E "s|^[#[:space:]]*${key}[[:space:]]+.*|${key} ${value}|" "$SSHD_CONFIG"
  else
    echo "${key} ${value}" >> "$SSHD_CONFIG"
  fi
}

echo "===== sshd_config更新 ====="

# ポート変更
set_sshd_option "Port" "$NEW_PORT"

# 検証用の推奨設定
set_sshd_option "PermitRootLogin" "no"
set_sshd_option "PasswordAuthentication" "no"
set_sshd_option "PubkeyAuthentication" "yes"
set_sshd_option "PermitEmptyPasswords" "no"

set_sshd_option "UsePAM" "yes"

set_sshd_option "X11Forwarding" "no"
set_sshd_option "AllowTcpForwarding" "yes"

set_sshd_option "MaxAuthTries" "6"
set_sshd_option "LoginGraceTime" "60"

set_sshd_option "ClientAliveInterval" "300"
set_sshd_option "ClientAliveCountMax" "6"

echo "===== ファイアウォール設定 ====="

# UFW
if command -v ufw >/dev/null 2>&1; then
  if ufw status | head -n1 | grep -qiE '^Status:[[:space:]]+active$'; then
    ufw allow "${NEW_PORT}/tcp"
  fi
fi

# 構文チェック
echo "===== sshd構文チェック ====="

if ! sshd -t; then
  echo "エラー: sshd_configに問題があります"
  rollback
  exit 1
fi

if ! sshd -T | awk -v port="$NEW_PORT" '$1 == "port" && $2 == port { found = 1 } END { exit !found }'; then
  echo "エラー: sshdの有効設定にPort ${NEW_PORT}が反映されていません" >&2
  rollback
  exit 1
fi

echo "===== systemd設定再生成 ====="

# Ubuntu Cloud Imageではssh.socketによるsocket activationが既定。
# sshd_configのPortを変更しただけでは、systemdが旧ポートをlistenし続ける。
systemctl daemon-reload

SOCKET_ACTIVATION=false
if systemctl is-active --quiet ssh.socket || systemctl is-enabled --quiet ssh.socket; then
  SOCKET_ACTIVATION=true

  if ! systemctl show ssh.socket --property=Listen --value \
      | grep -Eq "(^|[[:space:]])([^[:space:]]*:)?${NEW_PORT}([[:space:]]|$)"; then
    echo "エラー: ssh.socketのListenStreamに${NEW_PORT}が生成されていません" >&2
    rollback
    exit 1
  fi
fi

echo "===== SSH再起動 ====="

if [ "$SOCKET_ACTIVATION" = true ]; then
  systemctl restart ssh.socket
  # 起動済みsshdにも新しいsocketを渡すためserviceも再起動する。
  # ssh.serviceはKillMode=processのため、既存の接続sessionは維持される。
  systemctl restart ssh.service
else
  systemctl restart ssh.service
fi

echo "===== Listen確認 ====="

if ! ss -H -lnt | awk -v port=":${NEW_PORT}" '$4 ~ (port "$") { found = 1 } END { exit !found }'; then
  echo "エラー: TCP ${NEW_PORT}でsshdがlistenしていません" >&2
  rollback
  exit 1
fi

ss -H -lntp | awk -v port=":${NEW_PORT}" '$4 ~ (port "$")'

echo ""
echo "===== 完了 ====="
echo ""
echo "新しい接続方法"
echo "ssh -p ${NEW_PORT} <user>@<server-ip>"
echo "socket activation: ${SOCKET_ACTIVATION}"
echo ""
echo "【重要】"
echo "1. EC2のセキュリティグループで TCP ${NEW_PORT} を許可"
echo "2. 新しいターミナルで接続確認"
echo "3. 確認後に22番を閉じる"
echo "4. 今のSSHセッションは閉じない"
