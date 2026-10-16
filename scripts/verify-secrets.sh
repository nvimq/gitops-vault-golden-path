#!/usr/bin/env bash
set -euo pipefail

APP_URL="${APP_URL:-http://127.0.0.1:18080}"
MAX_WAIT_SECONDS="${MAX_WAIT_SECONDS:-60}"

echo "============================================================"
echo " [VERIFY] Dynamic Vault Secrets & Database Rotation Test"
echo "============================================================"

echo "==> 1. Waiting for sample-app to respond at ${APP_URL}..."
START_TIME=$(date +%s)
while true; do
    if curl -s -f "${APP_URL}/healthz" >/dev/null 2>&1; then
        break
    fi
    CURRENT_TIME=$(date +%s)
    ELAPSED=$((CURRENT_TIME - START_TIME))
    if [[ ${ELAPSED} -ge ${MAX_WAIT_SECONDS} ]]; then
        echo "Error: timed out after ${MAX_WAIT_SECONDS}s waiting for ${APP_URL}/healthz" >&2
        exit 1
    fi
    sleep 2
done
echo "==> Sample app /healthz is OK."

echo "==> 2. Fetching current credential info (/info)..."
INFO_JSON=$(curl -s -f "${APP_URL}/info")
echo "${INFO_JSON}" | python3 -m json.tool

DB_USER=$(echo "${INFO_JSON}" | python3 -c "import sys, json; print(json.load(sys.stdin).get('db_user', ''))")
LEASE_ID=$(echo "${INFO_JSON}" | python3 -c "import sys, json; print(json.load(sys.stdin).get('lease_id', ''))")
LEASE_TTL=$(echo "${INFO_JSON}" | python3 -c "import sys, json; print(json.load(sys.stdin).get('lease_duration_seconds', 0))")
ITEMS_COUNT=$(echo "${INFO_JSON}" | python3 -c "import sys, json; print(json.load(sys.stdin).get('items_count', 0))")

if [[ -z "${DB_USER}" || "${DB_USER}" == "null" ]]; then
    echo "Error: db_user is empty. App failed to acquire dynamic Vault credentials." >&2
    exit 1
fi

echo "==> Active dynamic database user: ${DB_USER}"
echo "==> Vault lease ID:               ${LEASE_ID}"
echo "==> Lease TTL (seconds):          ${LEASE_TTL}s"
echo "==> Total database rows:          ${ITEMS_COUNT}"

# Security assertion: ensure password is never leaked in json
if echo "${INFO_JSON}" | grep -iq "password"; then
    echo "CRITICAL: 'password' field detected in /info response!" >&2
    exit 1
fi
echo "==> Confirmed: zero password leakage in /info response."

echo "==> 3. Querying database through sample-app (/query)..."
QUERY_JSON=$(curl -s -f "${APP_URL}/query")
echo "${QUERY_JSON}" | python3 -m json.tool

EXECUTED_BY=$(echo "${QUERY_JSON}" | python3 -c "import sys, json; print(json.load(sys.stdin).get('executed_by', ''))")
TOTAL_ITEMS=$(echo "${QUERY_JSON}" | python3 -c "import sys, json; print(json.load(sys.stdin).get('total_items', 0))")

CURRENT_INFO_USER=$(curl -s -f "${APP_URL}/info" | python3 -c "import sys, json; print(json.load(sys.stdin).get('db_user', ''))")
if [[ "${EXECUTED_BY}" != "${CURRENT_INFO_USER}" ]]; then
    echo "Error: expected query execution user '${CURRENT_INFO_USER}', got '${EXECUTED_BY}'" >&2
    exit 1
fi
DB_USER="${CURRENT_INFO_USER}"

if [[ "${TOTAL_ITEMS}" -lt 1 ]]; then
    echo "Error: expected at least 1 database row, got ${TOTAL_ITEMS}" >&2
    exit 1
fi
echo "==> Query executed successfully by dynamic role ${EXECUTED_BY}."

echo "==> 4. Triggering on-demand dynamic credential rotation (/refresh)..."
REFRESH_JSON=$(curl -s -X POST -f "${APP_URL}/refresh")
echo "${REFRESH_JSON}" | python3 -m json.tool

PREV_USER=$(echo "${REFRESH_JSON}" | python3 -c "import sys, json; print(json.load(sys.stdin).get('previous_user', ''))")
NEW_USER=$(echo "${REFRESH_JSON}" | python3 -c "import sys, json; print(json.load(sys.stdin).get('current_user', ''))")

echo "==> Previous dynamic user: ${PREV_USER}"
echo "==> Rotated dynamic user:  ${NEW_USER}"

if [[ "${PREV_USER}" == "${NEW_USER}" ]]; then
    echo "Error: credential rotation failed - username did not change (${PREV_USER} == ${NEW_USER})" >&2
    exit 1
fi

echo "==> 5. Verifying database query with rotated credentials..."
POST_ROTATE_QUERY=$(curl -s -f "${APP_URL}/query")
NEW_EXECUTED_BY=$(echo "${POST_ROTATE_QUERY}" | python3 -c "import sys, json; print(json.load(sys.stdin).get('executed_by', ''))")

if [[ "${NEW_EXECUTED_BY}" != "${NEW_USER}" ]]; then
    echo "Error: post-rotation query user '${NEW_EXECUTED_BY}' does not match new user '${NEW_USER}'" >&2
    exit 1
fi

echo "============================================================"
echo " [SUCCESS] Dynamic credentials rotate cleanly & query Postgres"
echo " Initial Dynamic User: ${DB_USER}"
echo " Rotated Dynamic User: ${NEW_USER}"
echo "============================================================"
