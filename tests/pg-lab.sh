#!/bin/bash
# PostgreSQL lab for zabbix-dump backup/restore tests (rootful podman).
#
# One PostgreSQL 16 + TimescaleDB container holding one Zabbix database per
# version (zabbix50, zabbix60, ...) plus TimescaleDB variants (zabbix70ts, ...)
# whose history/trends tables are hypertables. No zabbix-server, no frontend:
# each schema is loaded from the create.sql.gz shipped in the matching
# zabbix-server-pgsql image (timescaledb.sql too, for the *ts databases), then a
# little runtime data is seeded (see seed()) so a backup/restore test has
# something to check: data that must NOT be carried over and PROBLEM state that
# must be reset.
#
#   sudo ./pg-lab.sh                     # create/complete the lab (idempotent)
#   sudo SEED=no ./pg-lab.sh             # schema only, no runtime data
#   sudo RESET="74 80ts" ./pg-lab.sh     # drop and rebuild zabbix74 and zabbix80ts
#   sudo VERS="70 80" TSVERS= ./pg-lab.sh  # only these versions, no TimescaleDB
#   sudo VERS= TSVERS=80 ./pg-lab.sh     # only zabbix80ts
#
# The image is a plain PostgreSQL with the timescaledb extension available: it
# is only created in the *ts databases.
set -euo pipefail
VERS="${VERS-50 60 64 70 74 80}"           # empty: TimescaleDB databases only
TSVERS="${TSVERS-70 80}"                  # versions also created with TimescaleDB
SEED="${SEED:-yes}"; RESET="${RESET:-}"
NET="${NET:-zbxlab}"                      # podman network (created if missing)
SECRETS="${SECRETS:-/opt/zbx-mcp-lab/secrets}"
C="${CONTAINER:-zbx-pgtest}"; VOLUME="${VOLUME:-zbxlab-pgtestdata}"
IMAGE="${IMAGE:-docker.io/timescale/timescaledb:2.32.1-pg16}"
TSDIR=/zbx-lab/timescaledb                # timescaledb.sql per *ts database, used by the tests
dot(){ echo "${1:0:1}.${1:1}"; }

install -d -m 700 "$SECRETS"
[ -s "$SECRETS/pgtest-zabbix" ] || (umask 077; openssl rand -base64 24 | tr -d '/+=\n' > "$SECRETS/pgtest-zabbix")
PW=$(cat "$SECRETS/pgtest-zabbix")

podman network exists "$NET" || podman network create "$NET"
if ! podman container exists "$C"; then
  podman run -d --name "$C" --network "$NET" --restart unless-stopped \
    -e POSTGRES_USER=zabbix -e POSTGRES_PASSWORD="$PW" -e POSTGRES_DB=postgres \
    -v "$VOLUME:/var/lib/postgresql/data" \
    "$IMAGE"
fi
# the entrypoint restarts the server once after init: wait for a stable instance
until podman exec "$C" pg_isready -U zabbix -d postgres >/dev/null 2>&1 \
  && sleep 2 && podman exec "$C" pg_isready -U zabbix -d postgres >/dev/null 2>&1; do sleep 2; done
podman exec "$C" mkdir -p "$TSDIR"
sql(){ podman exec -i "$C" psql -U zabbix -X -q -At -v ON_ERROR_STOP=1 "$@"; }

seed(){ # $1 = db
  local db=$1 rt=triggers
  [ -n "$(sql -d "$db" -c "select 1 from pg_tables where schemaname='public' and tablename='trigger_rtdata'")" ] && rt=trigger_rtdata
  sql -d "$db" <<EOF
UPDATE $rt SET value = 1, lastchange = 1764000000, error = 'seed'
 WHERE triggerid IN (SELECT triggerid FROM $rt ORDER BY triggerid LIMIT 3);
INSERT INTO events (eventid,source,object,objectid,clock,value,acknowledged,ns,name,severity)
  SELECT 1,0,0,MIN(triggerid),1764000000,1,0,0,'seed problem',3 FROM triggers WHERE flags = 0;
INSERT INTO problem (eventid,source,object,objectid,clock,ns,name,severity)
  SELECT 1,0,0,objectid,clock,0,name,severity FROM events WHERE eventid = 1;
INSERT INTO history (itemid,clock,value,ns)
  SELECT (SELECT MIN(itemid) FROM items WHERE value_type = 0), 1764000000 + g*60, g, 0 FROM generate_series(0,2) g;
INSERT INTO task (taskid,type,status,clock) VALUES (1,1,1,1764000000),(2,1,1,1764000000);
INSERT INTO task_data (taskid,type,data,parent_taskid) VALUES (1,0,'seed',1);
INSERT INTO task_result (taskid,status,parent_taskid,info) VALUES (2,1,2,'seed');
EOF
  if [ "$rt" == trigger_rtdata ]; then   # Zabbix 8.0+ runtime tables
    sql -d "$db" <<EOF
INSERT INTO history_json (itemid,clock,ns,value) SELECT MIN(itemid),1764000000,0,'{"seed":1}' FROM items;
INSERT INTO cep_window (cep_windowid,cep_ruleid,group_by,tags,tags_value,created_at) VALUES (1,1,0,'','',1764000000);
INSERT INTO cep_window_event (cep_windowid,eventid,event_index) VALUES (1,1,0);
INSERT INTO dpop_jti_cache (jti,expires_at) VALUES ('11111111-1111-1111-1111-111111111111',1764000000);
EOF
  fi
}

# zabbix image file -> stdout ($1 = version x.y, $2 = file name)
zbxfile(){
  # shellcheck disable=SC2016  # $f is expanded inside the zabbix image
  podman run --rm --entrypoint /bin/sh "docker.io/zabbix/zabbix-server-pgsql:alpine-$1-latest" -c \
    'f=$(find /usr/share/doc/zabbix-server-postgresql -name "$0" | head -1); echo "using $f" >&2; cat "$f"' "$2"
}

DBS="$(for v in $VERS; do echo "$v"; done; for v in $TSVERS; do echo "${v}ts"; done)"
for d in $DBS; do
  v=${d%ts}; V=$(dot "$v"); db=zabbix$d; ts=no; tag="[$V]"
  if [ "$d" != "$v" ]; then ts=yes; tag="[$V ts]"; fi
  if [[ " $RESET " == *" $d "* ]]; then
    echo "$tag reset"; sql -d postgres -c "DROP DATABASE IF EXISTS $db"
  fi
  [ -n "$(sql -d postgres -c "select 1 from pg_database where datname='$db'")" ] \
    || sql -d postgres -c "CREATE DATABASE $db OWNER zabbix ENCODING 'UTF8' TEMPLATE template0"
  if [ -n "$(sql -d "$db" -c "select 1 from pg_tables where schemaname='public' and tablename='users'")" ]; then
    echo "$tag schema already loaded"; continue
  fi
  echo "$tag loading schema"
  if ! zbxfile "$V" create.sql.gz | podman exec -i "$C" sh -c "gunzip -c | psql -U zabbix -X -q -v ON_ERROR_STOP=1 -d $db >/dev/null"; then
    echo "$tag ERROR loading schema, dropping $db" >&2; sql -d postgres -c "DROP DATABASE $db"; exit 1
  fi
  if [ $ts == yes ]; then
    echo "$tag converting to hypertables"
    zbxfile "$V" timescaledb.sql | podman exec -i "$C" sh -c "cat > $TSDIR/$db.sql"
    sql -d "$db" -c "CREATE EXTENSION IF NOT EXISTS timescaledb CASCADE" >/dev/null
    if ! out=$(podman exec "$C" psql -U zabbix -X -q -v ON_ERROR_STOP=1 -d "$db" -f "$TSDIR/$db.sql" 2>&1); then
      echo "$out" | tail -5 >&2
      echo "$tag ERROR running timescaledb.sql, dropping $db" >&2; sql -d postgres -c "DROP DATABASE $db"; exit 1
    fi
    echo "$tag hypertables: $(sql -d "$db" -c "select count(*) from timescaledb_information.hypertables")"
  fi
  if [ "$SEED" == yes ]; then echo "$tag seeding runtime data"; seed "$db"; fi
  echo "$tag dbversion: $(sql -d "$db" -c 'select mandatory from dbversion limit 1')"
done
