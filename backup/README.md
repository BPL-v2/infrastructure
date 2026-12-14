# Database backups

Two independent backup paths:

1. **pgBackRest -> Backblaze B2** (physical, off-site, point-in-time recovery).
   See [pgBackRest](#pgbackrest-backblaze-b2) below.
2. **`pg_dump`** logical backups on the server, with a three-tier
   hourly -> daily -> weekly rotation (also the source of the dumps used for
   local development).

## Scripts

| Script       | Purpose                                                        |
| ------------ | ------------------------------------------------------------- |
| `backup.sh`  | Create/promote backups. `backup.sh {hourly\|daily\|weekly}`  |
| `restore.sh` | Restore a dump: `restore.sh <file.sql.gz> [db_name]`         |

`backup.sh hourly` runs `pg_dump | gzip` (uses `pigz` if installed).
`daily` and `weekly` don't re-dump — they promote (copy) the newest backup
from the tier below.

## Tiers & retention

| Tier   | Schedule            | Kept | Source        |
| ------ | ------------------- | ---- | ------------- |
| hourly | every hour          | 24   | fresh pg_dump |
| daily  | 00:00               | 7    | newest hourly |
| weekly | Sundays 00:05       | 12   | newest daily  |

Overridable via env: `BACKUP_DIR`, `KEEP_HOURLY`, `KEEP_DAILY`, `KEEP_WEEKLY`,
`CONTAINER_NAME`, `DB_USER`, `DB_NAME`, `MIN_SIZE_RATIO_PERCENT`.

## Storage location

Backups are written to `$BACKUP_DIR` (default `$HOME/backups`), **outside this
repo** so dumps are never committed. A second server pulls the dump directory
periodically for off-box retention — the box itself holds no long-term copy.

## Integrity checks

Every backup is validated before it is kept or promoted:

- `pg_dump` exit status is checked explicitly via `PIPESTATUS` (a failed dump
  can't be masked by a successful `gzip`).
- `gzip -t` must pass.
- The new file must be at least `MIN_SIZE_RATIO_PERCENT` (default 50%) of the
  previous file in the same tier, else it's treated as truncated and rejected.

A failed check deletes the bad file and exits non-zero, so a broken dump can't
propagate up the tiers (this previously happened — a 6 MB truncated dump was
promoted hourly -> daily -> weekly).

## Cron

```cron
0 * * * * /home/liberatorist/deployment-server/backup/backup.sh hourly
0 0 * * * /home/liberatorist/deployment-server/backup/backup.sh daily
5 0 * * 0 /home/liberatorist/deployment-server/backup/backup.sh weekly
```

Weekly is offset to 00:05 so the day's `daily` promotion finishes first.

## Restore notes

The dump contains TimescaleDB circular foreign-key constraints. A plain `psql`
restore normally handles them; if it errors on FK ordering, restore into a
fresh container + volume rather than an in-use database.

## pgBackRest (Backblaze B2)

Physical backups plus continuous WAL archiving into a Backblaze B2 bucket
(S3-compatible API). Restores to any point in time within the retention window.

- The `db` image is built from `pgbackrest/Dockerfile` (TimescaleDB + pgBackRest).
- Policy: `pgbackrest/conf/pgbackrest.conf`, mounted read-only at `/etc/pgbackrest`.
  The directory is mounted (not the file), so edits apply without a restart.
- Location and secrets: `PGBACKREST_*` variables in `.env` (the db container
  already loads `.env`).
- Postgres pushes every finished WAL segment via `archive_command`
  (asynchronously, at least every 5 minutes through `archive_timeout`).
- `backup/pgbackrest.sh` runs pgBackRest inside the container for cron and
  manual use.
- The db service needs `init: true`: otherwise Postgres (PID 1) adopts the
  async archiver's background process and restarts itself when a push fails.

| What            | Setting                                                   |
| --------------- | --------------------------------------------------------- |
| Encryption      | `aes-256-cbc`, client side, passphrase in `.env`          |
| Compression     | gzip level 3 (the Alpine package has no zstd/lz4)         |
| Incrementals    | block incremental + bundling (only changed blocks stored) |
| Retention       | 60 days of full backups + WAL (PITR), 7 differentials     |
| WAL queue limit | 4 GiB, then WAL is dropped rather than filling the disk   |
| Postgres        | `checkpoint_timeout=15min`, `max_wal_size=4GB`, `wal_compression=zstd` |

If the bucket is unreachable for a long time and the queue limit is hit, PITR
has a gap until the next full backup. `pgbackrest.sh check` and
`pgbackrest.sh info` show the state.

Expected size in B2 (measured December 2026): a full backup is ~1.8 GB. WAL is
~50 MB/day between events (~13 MB/day compressed) and was ~21 GB over the
Oct 2026 event (~5.5 GB compressed, before the WAL settings above). With 60 days
retention that is roughly 17 GB between events and 25–30 GB at most.

### One-time setup

1. **B2 bucket**: create a *private* bucket. Set its lifecycle rule to
   **"Keep only the last version of the file"**. Otherwise files that
   pgBackRest expires are only hidden, and you keep paying for them.
   B2 server-side encryption is not needed (pgBackRest already encrypts).
2. **B2 application key**: restrict it to that bucket with read and write access.
3. **Encryption passphrase**: `openssl rand -base64 48`. Store it in a password
   manager as well: **without it the backups cannot be restored.**
4. Add to `.env` on the server (the endpoint and region are shown on the bucket page):

   ```sh
   PGBACKREST_REPO1_S3_BUCKET=<bucket>
   PGBACKREST_REPO1_S3_ENDPOINT=s3.<region>.backblazeb2.com
   PGBACKREST_REPO1_S3_REGION=<region>            # e.g. eu-central-003
   PGBACKREST_REPO1_S3_KEY=<keyID>
   PGBACKREST_REPO1_S3_KEY_SECRET=<applicationKey>
   PGBACKREST_REPO1_CIPHER_PASS=<passphrase>
   ```

5. Build the image and recreate the db container. This restarts Postgres
   (a few seconds of downtime):

   ```sh
   docker compose build db
   docker compose up -d db
   ```

6. Initialise the repository, verify archiving and take the first full backup.
   Until `stanza-create` has run, WAL archiving fails and WAL collects in
   `pg_wal`, so run this right after step 5:

   ```sh
   backup/pgbackrest.sh stanza-create
   backup/pgbackrest.sh check
   backup/pgbackrest.sh full
   backup/pgbackrest.sh info
   ```

### Schedule

```cron
30 2 * * 0   /home/liberatorist/deployment-server/backup/pgbackrest.sh full >> /home/liberatorist/backups/pgbackrest.log 2>&1
30 2 * * 1-6 /home/liberatorist/deployment-server/backup/pgbackrest.sh diff >> /home/liberatorist/backups/pgbackrest.log 2>&1
```

Weekly full, daily differential (only what changed since the last full),
offset from the hourly `pg_dump` at :00. Each backup expires what falls out of
retention. Detailed logs are in the `pgbackrest_log` volume
(`docker exec db ls /var/log/pgbackrest`).

### Monitoring

`pgbackrest-exporter` (compose service) runs `pgbackrest info` every 10 minutes
and exposes the repository state to Prometheus (job `pgbackrest-exporter`).
It only reads the repository and gets just the `PGBACKREST_*` variables.
WAL archiving itself is covered by the `pg_stat_archiver_*` metrics from
postgres-exporter.

Import `grafana-dashboards/Database backups (pgBackRest).json` in Grafana
(Dashboards -> New -> Import, select the Prometheus data source). It shows:

- repository status (red on any error, also when B2 is unreachable)
- time since the last full backup and since the last backup of any type
  (red after 9 days / 30 hours)
- time since the last archived WAL segment and failed WAL pushes in 24 h
- stored sizes, number of backups, whether a WAL range for PITR exists
- WAL segments per hour, backup sizes and durations over time

There are no alerts yet: check the dashboard, especially before and during events.

### Restore

Restore the production database in place (latest state, or `--type=time`):

```sh
docker compose stop backend db
docker compose run --rm --no-deps --user postgres --entrypoint pgbackrest db \
  --stanza=bpl --delta restore \
  [--type=time --target="2026-12-14 17:00:00+00" --target-action=promote]
docker compose up -d
```

`--delta` reuses the files that are already correct in `db_data`. On a new
server, use an empty `db_data` volume and leave out `--delta`. After a
point-in-time restore Postgres starts a new timeline, and archiving continues
into the same repository.

**Restoring a copy anywhere else** (test restore, another machine): pass
`--archive-mode=off`. Otherwise the copy pushes its WAL into the production
repository. Use the same image, `pgbackrest/conf` and `PGBACKREST_*` variables,
and an empty volume:

```sh
docker run --rm --env-file .env -u postgres -v restore_test:/var/lib/postgresql/data \
  -v ./pgbackrest/conf:/etc/pgbackrest:ro --entrypoint pgbackrest \
  bpl-db:2.20.3-pg17-pgbackrest --stanza=bpl --archive-mode=off restore
```

Then start the same image on that volume, again with `--env-file .env` and the
config mount: recovery fetches WAL from the bucket with `archive-get`.
`backup/pgbackrest.sh verify` checks the repository contents without restoring.
