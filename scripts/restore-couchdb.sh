#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=error-trap.sh
. "${SCRIPT_DIR}/error-trap.sh"
DUMP_FILE="/tmp/restore.json"

AUTH=""
if [ -n "${DB_USER:-}" ] && [ -n "${DB_PASSWORD:-}" ]; then
  AUTH="${DB_USER}:${DB_PASSWORD}@"
fi
BASE_URL="http://${AUTH}${DB_HOST}:${DB_PORT}"

echo "Starting CouchDB restore: ${DB_HOST}:${DB_PORT}/${DB_NAME:-<all>}"

RESTORE_STEP="download"
"${SCRIPT_DIR}/s3-download.sh" "${S3_BUCKET}" "${S3_KEY}" "/tmp/download.json.gz" || { echo "ERROR: S3 download failed" >&2; exit 3; }

if [ -n "${ENCRYPTION_KEY:-}" ]; then
  RESTORE_STEP="decrypt"
  "${SCRIPT_DIR}/decrypt.sh" "/tmp/download.json.gz" "/tmp/decrypted.json.gz" || { echo "ERROR: Decryption failed" >&2; exit 4; }
  RESTORE_STEP="decompress"
  gunzip -c /tmp/decrypted.json.gz > "${DUMP_FILE}"
  rm -f /tmp/download.json.gz /tmp/decrypted.json.gz
else
  RESTORE_STEP="decompress"
  gunzip -c /tmp/download.json.gz > "${DUMP_FILE}"
  rm -f /tmp/download.json.gz
fi

RESTORE_STEP="restore"

# Keeps a CouchDB error text on one line, free of control characters and bounded in length.
oneline() {
  tr -cd '[:print:]' | cut -c1-200
}

# restore_database <db> <jq path to the rows array of that database in the dump>
restore_database() {
  local DB="$1" ROWS="$2" HAS_STUB INFO CODE DOC_COUNT BODY RESP RC=0 ERR REASON DETAIL

  # A dump taken before attachments were included holds stubs (no data). Read in an assignment, so a
  # dump that is not valid JSON reaches the error trap with jq's status.
  HAS_STUB=$(jq -r --arg db "$DB" "[${ROWS}[].doc._attachments? // {} | .[]? | select(type == \"object\" and .stub == true)] | length > 0" "${DUMP_FILE}")

  if [ "${HAS_STUB}" = "true" ]; then
    # Stubs only restore over documents that still exist. Into a missing or empty database every stub
    # document answers 412 missing_stub after other shards have been written: refuse before any write.
    INFO=$(mktemp)
    CODE=$(curl -s -o "${INFO}" -w '%{http_code}' "${BASE_URL}/${DB}") || CODE=""
    DOC_COUNT=""
    if [ "${CODE}" = "200" ]; then
      DOC_COUNT=$(jq -r 'if type == "object" and (.doc_count | type) == "number" then .doc_count else "" end' "${INFO}" 2>/dev/null) || DOC_COUNT=""
    fi
    rm -f "${INFO}"
    if [ "${CODE}" = "404" ] || [ "${DOC_COUNT}" = "0" ]; then
      echo "ERROR: backup of database ${DB} holds attachment stubs without their data (it was taken before attachments were included), cannot restore the attachments, database was not written" >&2
      exit 5
    fi
  fi

  # Create database if it doesn't exist
  curl -sf -X PUT "${BASE_URL}/${DB}" 2>/dev/null || true

  # Extract docs and strip _rev for clean insert
  # The body goes through a file: one argument is capped at 128 KiB, so curl -d "$VAR" fails on large databases.
  BODY=$(mktemp)
  RESP=$(mktemp)
  jq -c --arg db "$DB" "{docs: [${ROWS}[].doc | del(._rev)]}" "${DUMP_FILE}" > "${BODY}"
  CODE=$(curl -s -o "${RESP}" -w '%{http_code}' -X POST "${BASE_URL}/${DB}/_bulk_docs" \
    -H "Content-Type: application/json" \
    --data-binary @"${BODY}") || RC=$?
  rm -f "${BODY}"
  case "${CODE}" in
    2??) rm -f "${RESP}" ;;
    *)
      ERR=""
      REASON=""
      if [ "${RC}" -ne 0 ] || [ -z "${CODE}" ] || [ "${CODE}" = "000" ]; then
        DETAIL="no HTTP status (the request did not complete)"
      elif jq -e 'type == "object"' "${RESP}" > /dev/null 2>&1; then
        ERR=$(jq -r '(.error // "") | tostring' "${RESP}" | oneline) || ERR=""
        REASON=$(jq -r '(.reason // "") | tostring' "${RESP}" | oneline) || REASON=""
        DETAIL="HTTP ${CODE} error=${ERR:-none} reason=${REASON:-none}"
      else
        DETAIL="HTTP ${CODE} (response body is not JSON)"
      fi
      rm -f "${RESP}"
      if [ "${HAS_STUB}" = "true" ] && [ "${ERR}" = "missing_stub" ]; then
        DETAIL="${DETAIL}; the backup holds attachment stubs without their data (it was taken before attachments were included)"
      fi
      echo "ERROR: _bulk_docs failed for ${DB}: ${DETAIL}" >&2
      exit 5
      ;;
  esac
}

if [ -n "${DB_NAME:-}" ]; then
  # Single database restore
  echo "Restoring database: ${DB_NAME}"
  restore_database "${DB_NAME}" '.rows'
else
  # Multi-database restore
  # Read the list in an assignment: a failure inside a for-loop word list is ignored by set -e.
  DBS=$(jq -r 'if type == "object" then keys[] else error("not an object") end' "${DUMP_FILE}") || { echo "ERROR: Dump is not a valid multi-database CouchDB dump" >&2; exit 5; }
  # shellcheck disable=SC2086
  for DB in ${DBS}; do
    echo "Restoring database: ${DB}"
    restore_database "${DB}" '.[$db].rows'
  done
fi

rm -f "${DUMP_FILE}"
echo "CouchDB restore completed successfully"
