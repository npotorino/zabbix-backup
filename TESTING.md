# create test env

## mysql

```bash
docker network create zabbix-net

docker run --name mysql-server-test -t \
    -p 3306:3306 \
    -e MYSQL_DATABASE="zabbix" \
    -e MYSQL_USER="zabbix" \
    -e MYSQL_PASSWORD="zabbix_pwd" \
    -e MYSQL_ROOT_HOST="%" \
    -e MYSQL_ROOT_PASSWORD="root_pwd" \
    --network=zabbix-net \
    -v mysql-data22:/var/lib/mysql \
    --restart unless-stopped \
    --cap-add=sys_nice \
    -d mariadb \
    --character-set-server=utf8 \
    --collation-server=utf8_bin \
    --default-authentication-plugin=mysql_native_password \
    --disable-log-bin

docker run --name zabbix-server-mysql -t \
    -e DB_SERVER_HOST="mysql-server-test" \
    -e MYSQL_DATABASE="zabbix" \
    -e MYSQL_USER="zabbix" \
    -e MYSQL_PASSWORD="zabbix_pwd" \
    -e MYSQL_ROOT_PASSWORD="root_pwd" \
    --network=zabbix-net \
    --restart unless-stopped \
    -d zabbix/zabbix-server-mysql:alpine-6.0-latest
```

### web interface

not needed for backup/restore testing

```bash
docker run --name zabbix-web-nginx-mysql -t \
    -p 8888:8080 \
    -e DB_SERVER_HOST="mysql-server-test" \
    -e MYSQL_USER="zabbix" \
    -e MYSQL_PASSWORD="zabbix_pwd" \
    -e ZBX_SERVER_HOST="zabbix-server-mysql" \
    -e PHP_TZ="Europe/Riga" \
    --network=zabbix-net \
    --restart unless-stopped \
    -d zabbix/zabbix-web-nginx-mysql:alpine-6.0-latest
```

## postgresql

```bash
docker network create zabbix-net

docker run --name psql-server-test -t \
    -p 5432:5432 \
    -e POSTGRES_DB="zabbix" \
    -e POSTGRES_USER="zabbix" \
    -e POSTGRES_PASSWORD="zabbix_pwd" \
    --network=zabbix-net \
    -v psql-data22:/var/lib/postgresql/data \
    --restart unless-stopped \
    -d postgres:13-alpine

docker run --name zabbix-server-pgsql -t \
    -e DB_SERVER_HOST="psql-server-test" \
    -e POSTGRES_USER="zabbix" \
    -e POSTGRES_PASSWORD="zabbix_pwd" \
    --network=zabbix-net \
    --restart unless-stopped \
    -d zabbix/zabbix-server-pgsql:alpine-6.0-latest
```

## postgresql + timescaledb

```bash
docker network create zabbix-net

docker run --name timescaledb-server-test -t \
    -p 5432:5432 \
    -e POSTGRES_DB="zabbix" \
    -e POSTGRES_USER="zabbix" \
    -e POSTGRES_PASSWORD="zabbix_pwd" \
    --network=zabbix-net \
    -v tdb-data22:/var/lib/postgresql/data \
    --restart unless-stopped \
    -d timescale/timescaledb:latest-pg13

docker run --name zabbix-server-pgsql -t \
    -e DB_SERVER_HOST="timescaledb-server-test" \
    -e POSTGRES_USER="zabbix" \
    -e POSTGRES_PASSWORD="zabbix_pwd" \
    --network=zabbix-net \
    --restart unless-stopped \
    -d zabbix/zabbix-server-pgsql:alpine-6.0-latest
```


# clean env

```bash
docker rm -f zabbix-server-mysql mysql-server-test zabbix-web-nginx-mysql
docker rm -f zabbix-server-pgsql psql-server-test timescaledb-server-test zabbix-web-nginx-psql
docker volume rm mysql-data22 psql-data22 tdb-data22
docker network rm zabbix-net
```

# simple test commands

| desc | cmd |
|---|---|
| mysql | ./zabbix-dump -H ... -p zabbix_pwd -Z |
| mysql, stdout | ./zabbix-dump -H ... -p zabbix_pwd -Z -o - |
| psql | ./zabbix-dump -H ... -t psql -p zabbix_pwd -Z |
| psql, custom format | ./zabbix-dump -H ... -t psql -p zabbix_pwd -Z -C |

# Labs: backup/restore test on every Zabbix version

Two containers, one per database engine, each holding one Zabbix database per version. No
zabbix-server and no frontend are needed: the schema of each database is loaded from the
`create.sql.gz` shipped in the matching `zabbix/zabbix-server-mysql` / `zabbix-server-pgsql`
image.

| | MySQL | PostgreSQL |
|---|---|---|
| script | [`tests/mysql-lab.sh`](tests/mysql-lab.sh) | [`tests/pg-lab.sh`](tests/pg-lab.sh) |
| container | `zbx-mysql` | `zbx-pgtest` |
| image | `mysql:8.0` | `timescale/timescaledb:2.32.1-pg16` |
| databases | `zabbix50` `zabbix60` `zabbix64` `zabbix70` `zabbix74` `zabbix80` | same, plus `zabbix70ts` `zabbix80ts` (TimescaleDB hypertables) |

Each database is also seeded with a little runtime data, so a test has something to check:

- 3 triggers in PROBLEM state (`triggers.value`, `trigger_rtdata.value` on 8.0+): the reset in
  the dump must bring them back to OK;
- rows in `events`, `problem`, `history`, `task`, `task_data`, `task_result` and, on 8.0+,
  `history_json`, `cep_window`, `cep_window_event`, `dpop_jti_cache`: schema-only tables, so
  they must come back empty.

## Setup

Requires rootful podman and openssl. Both scripts are idempotent: re-running them only adds what
is missing.

```bash
sudo tests/mysql-lab.sh                     # create/complete the MySQL lab
sudo tests/pg-lab.sh                        # create/complete the PostgreSQL lab
sudo RESET="74 80" tests/mysql-lab.sh       # drop and rebuild zabbix74 and zabbix80
sudo RESET="80 80ts" tests/pg-lab.sh        # drop and rebuild zabbix80 and zabbix80ts
sudo VERS="70 80" TSVERS= tests/pg-lab.sh   # only these versions, no TimescaleDB
sudo SEED=no tests/mysql-lab.sh             # schema only, no runtime data
```

| variable | default | |
|---|---|---|
| `VERS` | `50 60 64 70 74 80` | Zabbix versions to create |
| `TSVERS` | `70 80` | (pg-lab only) versions also created as TimescaleDB databases (`zabbixNNts`) |
| `SEED` | `yes` | seed runtime data after loading the schema |
| `RESET` | — | databases to drop and rebuild (`80`, `80ts`, ...) |
| `NET` | `zbxlab` | podman network (created if missing) |
| `SECRETS` | `/opt/zbx-mcp-lab/secrets` | directory for the generated passwords (`mysql-root`, `mysql-zabbix`, `pgtest-zabbix`) |
| `CONTAINER` | `zbx-mysql` / `zbx-pgtest` | container name |
| `VOLUME` | `zbxlab-mysqldata` / `zbxlab-pgtestdata` | data volume |
| `IMAGE` | see above | database image |

Notes:

- MySQL **8.0**, not 8.4: Zabbix 5.0–6.4 do not support MySQL 8.4.
- `zabbix50` on MySQL uses `utf8mb3`: with `utf8mb4` some 5.0 indexes exceed InnoDB's 3072-byte
  key limit. Its `host_inventory` also exceeds the 8126-byte row limit, so the schema is loaded
  (and must be restored) with `SET SESSION innodb_strict_mode=OFF;`.
- `mysql-lab.sh` writes root's credentials to `/root/.my.cnf` inside the container, so `mysql`
  and `mysqldump` run there without a password; in `zbx-pgtest`, local connections as `zabbix`
  need no password either.
- The PostgreSQL image is a plain PostgreSQL with the `timescaledb` extension available: the
  extension is only created in the `*ts` databases. `pg-lab.sh` keeps the `timescaledb.sql` of
  each of them in `/zbx-lab/timescaledb/` inside the container, for the restore test.

## Run the test

Both images already have everything `zabbix-dump` needs (bash, the dump/restore clients, awk,
gzip), so the test runs inside the container. [`tests/check-restore.sh`](tests/check-restore.sh)
detects the engine, dumps `SRC_DB`, restores it into `SRC_DB_rst` as described in the README and
checks that:

- the restore runs without any SQL error;
- every table is restored;
- schema-only tables are empty and all other tables keep their row count (`changelog` may grow
  by the few rows written by the trigger reset);
- no trigger is left in PROBLEM state;
- TimescaleDB databases get their hypertables back (rebuilt with Zabbix's `timescaledb.sql`).

```bash
# MySQL
sudo podman cp zabbix-dump zbx-mysql:/tmp/zabbix-dump
sudo podman cp tests/check-restore.sh zbx-mysql:/tmp/check-restore.sh
for db in zabbix50 zabbix60 zabbix64 zabbix70 zabbix74 zabbix80; do
    sudo podman exec zbx-mysql bash /tmp/check-restore.sh $db
done

# PostgreSQL: plain format, then custom format (pg_restore + .post-restore.sql, .toc on TimescaleDB)
sudo podman cp zabbix-dump zbx-pgtest:/tmp/zabbix-dump
sudo podman cp tests/check-restore.sh zbx-pgtest:/tmp/check-restore.sh
for opt in "" "-C"; do
    for db in zabbix50 zabbix60 zabbix64 zabbix70 zabbix74 zabbix80 zabbix70ts zabbix80ts; do
        sudo podman exec zbx-pgtest bash /tmp/check-restore.sh $db $opt
    done
done
```

Each run ends with `RESULT <db>: PASS` or `FAIL` (exit code 1); dumps and logs are kept in
`/tmp/zbxbkp-test/<db>/` inside the container. Extra arguments are passed on to `zabbix-dump`
(e.g. `-N`, `-C`). With `-T` the PROBLEM check is expected to fail, since the reset is skipped.

The PostgreSQL restore runs with `ON_ERROR_STOP`, so the test drops the empty `public` schema of
the target database first: the dump creates it itself.

MySQL restores are much slower than PostgreSQL ones (minutes instead of seconds), because the
dump has one `INSERT` per row.

## Clean up

```bash
# restored copies and dumps only
for db in zabbix50 zabbix60 zabbix64 zabbix70 zabbix74 zabbix80; do
    sudo podman exec zbx-mysql mysql -e "DROP DATABASE IF EXISTS ${db}_rst"
done
for db in zabbix50 zabbix60 zabbix64 zabbix70 zabbix74 zabbix80 zabbix70ts zabbix80ts; do
    sudo podman exec zbx-pgtest psql -U zabbix -d postgres -c "DROP DATABASE IF EXISTS ${db}_rst"
done
sudo podman exec zbx-mysql rm -rf /tmp/zbxbkp-test
sudo podman exec zbx-pgtest rm -rf /tmp/zbxbkp-test

# the whole labs
sudo podman rm -f zbx-mysql zbx-pgtest
sudo podman volume rm zbxlab-mysqldata zbxlab-pgtestdata
```
