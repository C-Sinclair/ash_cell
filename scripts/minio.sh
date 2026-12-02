#!/usr/bin/env bash
#
# Starts a local S3 server and creates the test buckets, then waits for it to answer.
#
# Seventeen tests fail without an object store, and they fail loudly rather than
# skipping: the whole design rests on conditional-write semantics, so a mocked
# store would only ever confirm our own reading of them. That makes the store a
# build dependency rather than a convenience, which is why this is a script both CI
# and a laptop run rather than a paragraph in a README that drifts.
#
# It runs MinIO when `minio` is on PATH and RustFS otherwise. MinIO no longer
# publishes binaries, so CI installs RustFS.
#
# Credentials and ports match config/config.exs. Change them in one place.
#
#   scripts/minio.sh          # start, create buckets, wait, exit 0
#   scripts/minio.sh --wait   # only wait for an instance someone else started
set -euo pipefail

ENDPOINT="${ASHCELL_S3_ENDPOINT:-http://127.0.0.1:9010}"
BUCKET="${ASHCELL_S3_BUCKET:-ashcell-test}"
# A second bucket, for the tests that route cells to more than one store.
EU_BUCKET="${ASHCELL_S3_EU_BUCKET:-${BUCKET}-eu}"
REGION="${ASHCELL_S3_REGION:-us-east-1}"
ACCESS_KEY="${ASHCELL_S3_ACCESS_KEY_ID:-ashcell}"
SECRET_KEY="${ASHCELL_S3_SECRET_ACCESS_KEY:-ashcellsecret}"
DATA_DIR="${ASHCELL_MINIO_DIR:-${TMPDIR:-/tmp}/ashcell-minio}"
PORT="${ENDPOINT##*:}"

# Any HTTP status means the server is listening; an unsigned request gets a 403.
answering() {
  [ "$(curl -s -o /dev/null -w '%{http_code}' "${ENDPOINT}/" 2>/dev/null)" != "000" ]
}

wait_for_store() {
  for _ in $(seq 1 30); do
    answering && return 0
    sleep 1
  done
  echo "object store did not answer at ${ENDPOINT} within 30s" >&2
  return 1
}

if [ "${1:-}" != "--wait" ]; then
  if answering; then
    echo "object store already running at ${ENDPOINT}"
  else
    mkdir -p "${DATA_DIR}"

    if command -v minio >/dev/null 2>&1; then
      MINIO_ROOT_USER="${ACCESS_KEY}" MINIO_ROOT_PASSWORD="${SECRET_KEY}" \
        minio server "${DATA_DIR}" --address ":${PORT}" >"${DATA_DIR}/server.log" 2>&1 &
      echo "started minio at ${ENDPOINT} (log: ${DATA_DIR}/server.log)"
    elif command -v rustfs >/dev/null 2>&1; then
      RUSTFS_ACCESS_KEY="${ACCESS_KEY}" RUSTFS_SECRET_KEY="${SECRET_KEY}" \
        RUSTFS_ADDRESS=":${PORT}" RUSTFS_CONSOLE_ENABLE=false \
        rustfs "${DATA_DIR}" >"${DATA_DIR}/server.log" 2>&1 &
      echo "started rustfs at ${ENDPOINT} (log: ${DATA_DIR}/server.log)"
    else
      echo "neither minio nor rustfs is on PATH; install one (https://github.com/rustfs/rustfs/releases)" >&2
      exit 1
    fi
  fi
fi

wait_for_store

# The buckets have to exist before the first conditional write. Creating one that
# already exists answers 409, so this runs on every start rather than only the first.
# RustFS answers 503 for a moment after it starts listening, so a 503 is retried.
create_bucket() {
  local status
  for _ in $(seq 1 30); do
    status=$(curl -s -o /dev/null -w '%{http_code}' -X PUT \
      --aws-sigv4 "aws:amz:${REGION}:s3" --user "${ACCESS_KEY}:${SECRET_KEY}" \
      "${ENDPOINT}/${1}")

    case "${status}" in
      200 | 409) return 0 ;;
      503) sleep 1 ;;
      *) break ;;
    esac
  done

  echo "creating bucket ${1} answered ${status}" >&2
  return 1
}

create_bucket "${BUCKET}"
create_bucket "${EU_BUCKET}"

echo "buckets ${BUCKET} and ${EU_BUCKET} ready"
