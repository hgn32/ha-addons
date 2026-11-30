#!/usr/bin/with-contenv bashio
set -e

mkdir -p /share/nginx

# コンテナ本来のタイムゾーン（HA が渡す TZ）。下の GeoIP の処理が TZ=UTC を export する前に控えておき、
# ログのローテーションで付けるファイル名の日時に使う
LOCAL_TZ="${TZ:-}"

# busybox crond に登録する行（GeoIP の定期更新・ログのローテーション）。最後にまとめて crond を起動する
CRON_LINES=""

if [ ! -f /share/nginx/nginx.conf ]; then
  bashio::log.error "/share/nginx/nginx.conf not found"
  exit 1
fi
mkdir -p /etc/nginx
ln -sf /share/nginx/nginx.conf /etc/nginx/nginx.conf

# GeoIP を使わないモード（geoip_enabled: false）。未設定のときは従来どおり使う
GEOIP_ENABLED=true
if bashio::config.false 'geoip_enabled'; then
  GEOIP_ENABLED=false
  bashio::log.info "GeoIP は無効です（geoip_enabled: false）。GeoIP データベースの取得と定期更新はしません"
  # geoip2 ディレクティブは起動時に mmdb を開く。DB を取得しないので、設定に残っていると nginx が起動できない
  # ベースイメージの grep は BusyBox で --include が無いため、find で .conf を集めて渡す
  if USED=$(find /share/nginx -type f -name '*.conf' -exec grep -HnE '^[[:space:]]*geoip2[[:space:]]' {} +); then
    bashio::log.error "GeoIP を無効にしていますが、nginx の設定が geoip2 を使っています。次の行（とその変数を使う map など）を消すか、geoip_enabled を true に戻してください:"
    echo "${USED}"
    exit 1
  fi
fi

# アドオン設定（geoip_account_id + geoip_license_key）から /tmp/GeoIP.conf を生成する
GEOIP_CONF=""
if [ "${GEOIP_ENABLED}" = true ] && bashio::config.has_value 'geoip_account_id' && bashio::config.has_value 'geoip_license_key'; then
  ACCOUNT_ID=$(bashio::config 'geoip_account_id')
  LICENSE_KEY=$(bashio::config 'geoip_license_key')
  cat > /tmp/GeoIP.conf <<GEOIP
AccountID ${ACCOUNT_ID}
LicenseKey ${LICENSE_KEY}
EditionIDs GeoLite2-Country
DatabaseDirectory /var/lib/geoip
GEOIP
  GEOIP_CONF=/tmp/GeoIP.conf
fi

if [ -n "${GEOIP_CONF}" ]; then
  # mmdb はバックアップ対象外のコンテナ内 /var/lib/geoip に保存（再起動時に再取得される）
  mkdir -p /var/lib/geoip

  # 起動時に1回更新（従来どおり。初回失敗は set -e で起動を中断）
  geoipupdate -f "${GEOIP_CONF}"

  # 設定された cron スケジュール（UTC）で定期更新する。
  # geoip2 モジュールは reload しないと差し替えた mmdb を読み込まないため、
  # geoip_reload_nginx が true のときは更新成功後に nginx -s reload する。
  SCHEDULE=$(bashio::config 'geoip_update_schedule')
  if [ -n "${SCHEDULE}" ]; then
    export TZ="UTC"

    if bashio::config.true 'geoip_reload_nginx'; then
      RELOAD=true
    else
      RELOAD=false
    fi

    # cron のジョブ環境は最小のため、設定値は env ファイル経由で渡す
    cat > /etc/geoip-refresh.env <<EOF
GEOIP_CONF=${GEOIP_CONF}
GEOIP_RELOAD=${RELOAD}
EOF

    # 更新ラッパー（絶対パスで実行し、出力は /proc/1/fd/1 = アドオンログへ流す）
    cat > /usr/local/bin/geoip-refresh <<'EOF'
#!/usr/bin/env bash
export TZ="UTC"
exec >> /proc/1/fd/1 2>&1
. /etc/geoip-refresh.env
ts() { date '+%F %T %Z'; }
echo "[geoip-refresh] $(ts) running geoipupdate..."
if /usr/local/bin/geoipupdate -f "${GEOIP_CONF}"; then
  if [ "${GEOIP_RELOAD}" = "true" ]; then
    /usr/sbin/nginx -s reload \
      && echo "[geoip-refresh] $(ts) GeoIP database updated and nginx reloaded"
  else
    echo "[geoip-refresh] $(ts) GeoIP database updated (nginx reload disabled)"
  fi
else
  echo "[geoip-refresh] $(ts) geoipupdate failed; keeping existing database"
fi
EOF
    chmod +x /usr/local/bin/geoip-refresh

    # crond への登録は下でまとめて行う
    CRON_LINES+="${SCHEDULE} /usr/local/bin/geoip-refresh"$'\n'
    bashio::log.info "GeoIP update scheduled (UTC): '${SCHEDULE}', reload=${RELOAD}"
  else
    bashio::log.info "geoip_update_schedule is empty; scheduled GeoIP updates disabled"
  fi
elif [ "${GEOIP_ENABLED}" = true ]; then
  bashio::log.warning "geoip_account_id/geoip_license_key 未設定のため GeoIP DB を取得しません（GeoIP 機能は無効）"
fi

# --- アクセスログのローテーション
# /share/nginx/logs/*.log を log_rotate_schedule（cron 式・UTC）ごとに
# <名前>.log.<日時>.gz へ切り替え、log_retention_days 日より古い .gz を消す。
# 手順は nginx 公式の「Rotating Log-files」どおり: 名前を変える → master に USR1（nginx -s reopen）
# → master と worker が開き直したあとで圧縮する。https://nginx.org/en/docs/control.html
LOG_DIR=/share/nginx/logs
LOG_ROTATE_SCHEDULE="0 15 * * *"   # 毎日 15:00 UTC = 00:00 JST
if bashio::config.exists 'log_rotate_schedule'; then
  LOG_ROTATE_SCHEDULE=$(bashio::config 'log_rotate_schedule')
  if [ "${LOG_ROTATE_SCHEDULE}" = "null" ]; then
    LOG_ROTATE_SCHEDULE=""
  fi
fi
LOG_RETENTION_DAYS=14
if bashio::config.has_value 'log_retention_days'; then
  LOG_RETENTION_DAYS=$(bashio::config 'log_retention_days')
fi

if [ -n "${LOG_ROTATE_SCHEDULE}" ]; then
  mkdir -p "${LOG_DIR}"
  cat > /etc/log-rotate.env <<EOF
LOG_DIR=${LOG_DIR}
LOG_RETENTION_DAYS=${LOG_RETENTION_DAYS}
LOG_TZ=${LOCAL_TZ}
EOF

  # ローテーション本体（出力は /proc/1/fd/1 = アドオンのログタブへ流す）
  cat > /usr/local/bin/log-rotate <<'EOF'
#!/usr/bin/env bash
exec >> /proc/1/fd/1 2>&1
. /etc/log-rotate.env
# crond は UTC で動かしているので、ファイル名の日時はコンテナ本来のタイムゾーンで付ける
if [ -n "${LOG_TZ}" ]; then
  export TZ="${LOG_TZ}"
fi
ts() { date '+%F %T %Z'; }
shopt -s nullglob

STAMP=$(date '+%Y%m%d-%H%M%S')
ROTATED=()
for f in "${LOG_DIR}"/*.log; do
  [ -s "${f}" ] || continue
  if mv "${f}" "${f}.${STAMP}"; then
    ROTATED+=("${f}.${STAMP}")
  else
    echo "[log-rotate] $(ts) failed to rename ${f}"
  fi
done

if [ "${#ROTATED[@]}" -gt 0 ]; then
  if /usr/sbin/nginx -s reopen; then
    # master が開き直してから worker に開き直しを頼むので、少し待ってから圧縮する
    sleep 5
    for r in "${ROTATED[@]}"; do
      if gzip -f "${r}"; then
        echo "[log-rotate] $(ts) rotated ${r}.gz"
      else
        echo "[log-rotate] $(ts) failed to compress ${r}"
      fi
    done
  else
    # 開き直せていないと nginx は名前を変えたファイルに書き続けるため、圧縮しない
    echo "[log-rotate] $(ts) nginx -s reopen failed; renamed files are left uncompressed"
  fi
fi

# 保存期間を過ぎた圧縮済みログを消す
find "${LOG_DIR}" -maxdepth 1 -type f -name '*.log.*.gz' -mtime +"${LOG_RETENTION_DAYS}" | while read -r old; do
  rm -f "${old}" && echo "[log-rotate] $(ts) deleted ${old}"
done
EOF
  chmod +x /usr/local/bin/log-rotate

  CRON_LINES+="${LOG_ROTATE_SCHEDULE} /usr/local/bin/log-rotate"$'\n'
  bashio::log.info "Log rotation scheduled (UTC): '${LOG_ROTATE_SCHEDULE}', ${LOG_DIR}/*.log, keep ${LOG_RETENTION_DAYS} days"
else
  bashio::log.info "log_rotate_schedule is empty; log rotation disabled"
fi

# crontab を作成し crond をバックグラウンド起動（crond のログもアドオンログへ）。
# スケジュールは UTC で解釈する（nginx 本体のタイムゾーンは変えないよう、crond だけに TZ を渡す）
if [ -n "${CRON_LINES}" ]; then
  mkdir -p /etc/crontabs
  printf '%s' "${CRON_LINES}" > /etc/crontabs/root
  TZ=UTC crond -b -c /etc/crontabs -L /proc/1/fd/1 \
    || bashio::log.warning "failed to start crond; scheduled GeoIP updates and log rotation disabled"
fi

bashio::log.info "version:"
nginx -V
bashio::log.info "modules:"
ls -l /usr/lib/nginx/modules
bashio::log.info "/ssl:"
ls -l /ssl
bashio::log.info "starting nginx..."
exec nginx -g 'daemon off;'
