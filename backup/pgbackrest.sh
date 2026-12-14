#!/bin/bash
#
# Run pgBackRest inside the db container (physical backups + WAL archive in
# Backblaze B2). See backup/README.md.
#
#   pgbackrest.sh full|diff|incr   take a backup of that type (expires old ones afterwards)
#   pgbackrest.sh check            verify that WAL archiving into the repository works
#   pgbackrest.sh info             list backups and the WAL archive range
#   pgbackrest.sh stanza-create    one-time initialisation of the repository
#   pgbackrest.sh <anything else>  passed through, e.g. "verify" or "expire"

set -euo pipefail

CONTAINER_NAME="${CONTAINER_NAME:-db}"
STANZA="${STANZA:-bpl}"

if [ $# -lt 1 ]; then
    sed -n '3,12p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
fi

pgbackrest() {
    docker exec -u postgres "$CONTAINER_NAME" pgbackrest --stanza="$STANZA" "$@"
}

case "$1" in
    full|diff|incr)
        type="$1"; shift
        echo "$(date -Is) starting $type backup"
        pgbackrest backup --type="$type" "$@"
        echo "$(date -Is) $type backup finished"
        ;;
    *)
        pgbackrest "$@"
        ;;
esac
