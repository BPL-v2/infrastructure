# TimescaleDB plus pgBackRest. pgBackRest has to live in the same container as
# Postgres: archive_command runs it for every finished WAL segment.
ARG TIMESCALEDB_TAG=2.20.3-pg17
FROM timescale/timescaledb:${TIMESCALEDB_TAG}

RUN apk add --no-cache pgbackrest~=2.54 \
 && install -d -o postgres -g postgres -m 0750 \
      /var/spool/pgbackrest /var/log/pgbackrest /tmp/pgbackrest
