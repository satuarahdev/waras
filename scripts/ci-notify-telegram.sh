#!/bin/sh
# ==============================================================================
# Notifier Telegram untuk pipeline Woodpecker Satuarah.
# Dipanggil sebagai step terakhir dengan status [success, failure].
#
# Env wajib:
#   TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID, APP_LABEL
# Env opsional:
#   VERSION_KIND=cargo|pubspec|gradle|npm|versions|python
#   ARTIFACT_LABEL=APK|EXE|Extension|...
#   DOWNLOAD_URL=https://...
#   APP_CONTAINER=nama-container   (untuk diagnosa backend)
#   APP_PORT=25253 APP_HEALTH_PATH=/readyz APP_HEALTH_HEADER="Origin: ..."
#   SSH_HOST, SSH_USER, SSH_PASSWORD
#   DRY_RUN=1
#
# Script ini tidak pernah membuat pipeline gagal. Jika Telegram bermasalah,
# cukup print warning lalu exit 0.
# ==============================================================================
set -u

if [ -z "${TELEGRAM_BOT_TOKEN:-}" ] || [ -z "${TELEGRAM_CHAT_ID:-}" ]; then
  echo "⚠️ telegram_bot_token / telegram_chat_id belum diset; notifikasi dilewati."
  exit 0
fi

if ! command -v curl >/dev/null 2>&1; then
  echo "⚠️ curl tidak tersedia; notifikasi dilewati."
  exit 0
fi

APP_LABEL="${APP_LABEL:-${CI_REPO:-unknown}}"
STATUS="${CI_PIPELINE_STATUS:-success}"
EVENT="${CI_PIPELINE_EVENT:-push}"
BRANCH="${CI_COMMIT_BRANCH:-${CI_COMMIT_TAG:-unknown}}"
SHORT_SHA=$(printf '%s' "${CI_COMMIT_SHA:-unknown}" | cut -c1-7)
PIPELINE_NUMBER="${CI_PIPELINE_NUMBER:-0}"
PIPELINE_URL="${CI_PIPELINE_URL:-https://woodpecker.satuarah.id/repos/${CI_REPO_ID:-0}/pipeline/${PIPELINE_NUMBER}}"
VERSION_KIND="${VERSION_KIND:-}"
ARTIFACT_LABEL="${ARTIFACT_LABEL:-}"
DOWNLOAD_URL="${DOWNLOAD_URL:-}"
DOWNLOAD_LABEL="${DOWNLOAD_LABEL:-$ARTIFACT_LABEL}"
SUCCESS_TITLE="${SUCCESS_TITLE:-}"
FAILURE_TITLE="${FAILURE_TITLE:-}"
APP_CONTAINER="${APP_CONTAINER:-}"
APP_PORT="${APP_PORT:-}"
APP_HEALTH_PATH="${APP_HEALTH_PATH:-/health}"
APP_HEALTH_HEADER="${APP_HEALTH_HEADER:-}"

# ---------------------------------------------------------------------------
# Versi aplikasi
# ---------------------------------------------------------------------------
VERSION=""
case "$VERSION_KIND" in
  cargo)
    [ -f Cargo.toml ] && VERSION=$(awk -F'"' '/^version[[:space:]]*=/ {print $2; exit}' Cargo.toml 2>/dev/null || true)
    ;;
  pubspec)
    [ -f pubspec.yaml ] && VERSION=$(awk '/^version:/ {print $2; exit}' pubspec.yaml 2>/dev/null | tr -d '\r' || true)
    ;;
  gradle)
    [ -f app/build.gradle.kts ] && VERSION=$(sed -n 's/.*versionName[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' app/build.gradle.kts 2>/dev/null | head -1 || true)
    ;;
  npm)
    [ -f package.json ] && VERSION=$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' package.json 2>/dev/null | head -1 || true)
    ;;
  versions)
    if [ -f versions.json ]; then
      VERSION=$(sed -n 's/.*"chrome"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' versions.json 2>/dev/null | head -1 || true)
      [ -n "$VERSION" ] || VERSION=$(sed -n 's/.*"edge"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' versions.json 2>/dev/null | head -1 || true)
      [ -n "$VERSION" ] || VERSION=$(sed -n 's/.*"firefox"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' versions.json 2>/dev/null | head -1 || true)
    fi
    ;;
  python)
    [ -f app/_version.py ] && VERSION=$(sed -n 's/.*__version__[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' app/_version.py 2>/dev/null | head -1 || true)
    ;;
esac

if [ -z "$VERSION" ]; then
  if [ -n "${CI_COMMIT_TAG:-}" ]; then
    VERSION="$CI_COMMIT_TAG"
  else
    VERSION="unknown"
  fi
fi

case "$VERSION" in
  v*) VERSION_LABEL="$VERSION" ;;
  *)  VERSION_LABEL="v$VERSION" ;;
esac

# ---------------------------------------------------------------------------
# Skip senyap: build artefak yang versinya sudah terbit.
# Manual run tetap dinotifikasi (dengan label "dilewati").
# ---------------------------------------------------------------------------
SKIP_REASON=""
if [ "$STATUS" = "success" ]; then
  if [ -f ci-release.env ]; then
    # shellcheck disable=SC1091
    . ./ci-release.env
    if [ "${RELEASE_RESULT:-released}" = "skipped" ]; then
      SKIP_REASON="Versi $VERSION_LABEL sudah terbit"
    fi
  fi
  if [ -z "$SKIP_REASON" ] && [ -f ci-plan.env ]; then
    # shellcheck disable=SC1091
    . ./ci-plan.env
    if [ "${PLAN_PUBLISH:-none}" = "none" ]; then
      SKIP_REASON="Tidak ada versi baru"
    fi
  fi
  if [ -n "$SKIP_REASON" ] && [ "$EVENT" != "manual" ]; then
    echo "⏭️ $SKIP_REASON; notifikasi sukses dilewati."
    exit 0
  fi
fi

# ---------------------------------------------------------------------------
# HTML escape
# ---------------------------------------------------------------------------
html_escape() {
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

sanitize_log() {
  tr -d '\r' | awk '{gsub(/\033\[[0-9;]*m/, ""); print}'
}

# ---------------------------------------------------------------------------
# Diagnosa kegagalan backend via SSH (opsional)
# ---------------------------------------------------------------------------
SSH_READY=0
if [ -n "${SSH_HOST:-}" ] && [ -n "${SSH_USER:-}" ] && [ -n "${SSH_PASSWORD:-}" ]; then
  if command -v sshpass >/dev/null 2>&1; then
    SSH_READY=1
    export SSHPASS="$SSH_PASSWORD"
    SSH_OPTS="-p 22 -o StrictHostKeyChecking=no -o ConnectTimeout=10"
  fi
fi

HEALTH_TEXT=""
if [ "$STATUS" = "failure" ] && [ "$SSH_READY" = "1" ] && [ -n "$APP_PORT" ]; then
  HEALTH_CMD="curl -sS -o /dev/null -w '%{http_code}' --max-time 5"
  if [ -n "$APP_HEALTH_HEADER" ]; then
    HEALTH_CMD="$HEALTH_CMD -H \"$APP_HEALTH_HEADER\""
  fi
  HEALTH_CMD="$HEALTH_CMD http://127.0.0.1:$APP_PORT$APP_HEALTH_PATH"
  HEALTH_CODE=$(sshpass -e ssh -n $SSH_OPTS "$SSH_USER@$SSH_HOST" "$HEALTH_CMD" 2>/dev/null || true)
  case "$HEALTH_CODE" in
    200|204) HEALTH_TEXT="sehat (HTTP $HEALTH_CODE)" ;;
    ""|000)  HEALTH_TEXT="tidak merespons" ;;
    *)       HEALTH_TEXT="TIDAK sehat (HTTP $HEALTH_CODE)" ;;
  esac
fi

ERROR_TEXT=""
if [ "$STATUS" = "failure" ]; then
  if [ -f ci-error.txt ]; then
    ERROR_TEXT=$(tail -n 12 ci-error.txt 2>/dev/null | sanitize_log | tail -c 900 || true)
  fi
  if [ -z "$ERROR_TEXT" ] && [ -f ci-release.log ]; then
    ERROR_TEXT=$(tail -n 12 ci-release.log 2>/dev/null | sanitize_log | tail -c 900 || true)
  fi
  if [ -z "$ERROR_TEXT" ] && [ "$SSH_READY" = "1" ] && [ -n "$APP_CONTAINER" ]; then
    DIAG=$(sshpass -e ssh -n $SSH_OPTS "$SSH_USER@$SSH_HOST" "
      echo STATE=\$(docker inspect -f '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{end}}' '$APP_CONTAINER' 2>/dev/null || echo missing)
      docker logs --tail 8 '$APP_CONTAINER' 2>&1 || true
    " 2>&1 || true)
    CONTAINER_STATE=$(printf '%s\n' "$DIAG" | sed -n 's/^STATE=//p' | head -1)
    case "$CONTAINER_STATE" in
      'running|healthy'|'running|')
        ERROR_TEXT="Produksi masih Up & sehat. Kemungkinan kegagalan terjadi saat build/canary; detail lengkap ada di log pipeline."
        ;;
      *)
        ERROR_TEXT=$(printf '%s\n' "$DIAG" | grep -v '^STATE=' | sanitize_log | tail -n 10 | tail -c 900 || true)
        ;;
    esac
  fi
  if [ -z "$ERROR_TEXT" ]; then
    ERROR_TEXT="Tidak ada excerpt log lokal. Buka pipeline untuk detail error build."
  fi
fi

# ---------------------------------------------------------------------------
# Durasi
# ---------------------------------------------------------------------------
DURATION=""
if [ -n "${CI_PIPELINE_STARTED:-}" ]; then
  NOW=$(date +%s 2>/dev/null || echo 0)
  if [ "$NOW" -gt 0 ] && [ "$CI_PIPELINE_STARTED" -gt 0 ] 2>/dev/null; then
    SECS=$((NOW - CI_PIPELINE_STARTED))
    [ "$SECS" -lt 0 ] && SECS=0
    DURATION="$((SECS / 60))m $((SECS % 60))s"
  fi
fi

# ---------------------------------------------------------------------------
# Susun pesan
# ---------------------------------------------------------------------------
APP_LABEL_ESC=$(html_escape "$APP_LABEL")
BRANCH_ESC=$(html_escape "$BRANCH")
if [ "$STATUS" = "success" ]; then
  if [ -n "$SKIP_REASON" ]; then
    TITLE="⏭️ $SKIP_REASON — build dilewati"
  elif [ -n "$SUCCESS_TITLE" ]; then
    TITLE="$SUCCESS_TITLE"
  elif [ -n "$ARTIFACT_LABEL" ]; then
    TITLE="🚀 Rilis $ARTIFACT_LABEL sukses"
  else
    TITLE="🚀 Deploy sukses"
  fi

  TEXT="✅ <b>$APP_LABEL_ESC</b> <code>$VERSION_LABEL</code>
$TITLE
📦 <code>$SHORT_SHA</code> · $BRANCH_ESC · $EVENT"
  if [ -n "$DURATION" ]; then
    TEXT="$TEXT
⏱️ $DURATION"
  fi
  if [ -n "$DOWNLOAD_URL" ]; then
    TEXT="$TEXT
⬇️ <a href=\"$DOWNLOAD_URL\">Download ${DOWNLOAD_LABEL:-artefak}</a>"
  fi
  TEXT="$TEXT
🔗 <a href=\"$PIPELINE_URL\">Pipeline #$PIPELINE_NUMBER</a>"
else
  if [ -n "$FAILURE_TITLE" ]; then
    TITLE="$FAILURE_TITLE"
  elif [ -n "$ARTIFACT_LABEL" ]; then
    TITLE="💥 Rilis $ARTIFACT_LABEL GAGAL"
  else
    TITLE="💥 Deploy GAGAL"
  fi

  ERROR_ESC=$(html_escape "$ERROR_TEXT")
  TEXT="❌ <b>$APP_LABEL_ESC</b> <code>$VERSION_LABEL</code>
$TITLE
📦 <code>$SHORT_SHA</code> · $BRANCH_ESC · $EVENT"
  if [ -n "$HEALTH_TEXT" ]; then
    TEXT="$TEXT
🩺 Produksi: $HEALTH_TEXT"
  fi
  TEXT="$TEXT
🧾 <b>Error:</b>
<pre>$ERROR_ESC</pre>
🔗 <a href=\"$PIPELINE_URL\">Buka log pipeline #$PIPELINE_NUMBER</a>"
fi

if [ "${DRY_RUN:-0}" = "1" ]; then
  printf '%s\n' "$TEXT"
  exit 0
fi

RESPONSE=$(curl -sS --max-time 20 --retry 2 --retry-delay 2 -X POST \
  "https://api.telegram.org/bot$TELEGRAM_BOT_TOKEN/sendMessage" \
  --data-urlencode "chat_id=$TELEGRAM_CHAT_ID" \
  --data-urlencode "parse_mode=HTML" \
  --data-urlencode "disable_web_page_preview=true" \
  --data-urlencode "text=$TEXT" 2>&1) || {
  echo "⚠️ Gagal menghubungi Telegram; notifikasi dilewati."
  exit 0
}

if printf '%s' "$RESPONSE" | grep -q '"ok":true'; then
  echo "✅ Notifikasi Telegram terkirim."
else
  echo "⚠️ Telegram menolak pesan: $(printf '%s' "$RESPONSE" | head -c 300)"
fi

exit 0
