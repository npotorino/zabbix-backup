#!/bin/bash
# MySQL lab for zabbix-dump backup/restore tests (rootful podman).
#
# One MySQL 8.0 container holding one Zabbix database per version (zabbix50,
# zabbix60, ...). No zabbix-server, no frontend: each schema is loaded from the
# create.sql.gz shipped in the matching zabbix-server-mysql image, then a little
# runtime data is seeded (see seed()) so a backup/restore test has something to
# check: data that must NOT be carried over and PROBLEM state that must be reset.
#
#   sudo ./mysql-lab.sh                  # create/complete the lab (idempotent)
#   sudo SEED=no ./mysql-lab.sh          # schema only, no runtime data
#   sudo RESET="74 80" ./mysql-lab.sh    # drop and rebuild zabbix74 and zabbix80
#   sudo VERS="70 80" ./mysql-lab.sh     # only these versions
#
# MySQL 8.0 (not 8.4) because Zabbix 5.0-6.4 do not support MySQL 8.4.
set -euo pipefail
VERS="${VERS:-50 60 64 70 74 80}"
SEED="${SEED:-yes}"; RESET="${RESET:-}"
NET="${NET:-zbxlab}"                      # podman network (created if missing)
SECRETS="${SECRETS:-/opt/zbx-mcp-lab/secrets}"
C="${CONTAINER:-zbx-mysql}"; VOLUME="${VOLUME:-zbxlab-mysqldata}"
IMAGE="${IMAGE:-docker.io/library/mysql:8.0}"
dot(){ echo "${1:0:1}.${1:1}"; }

install -d -m 700 "$SECRETS"
for f in mysql-root mysql-zabbix; do
  [ -s "$SECRETS/$f" ] || (umask 077; openssl rand -base64 24 | tr -d '/+=\n' > "$SECRETS/$f")
done
ROOTPW=$(cat "$SECRETS/mysql-root"); PW=$(cat "$SECRETS/mysql-zabbix")

podman network exists "$NET" || podman network create "$NET"
if ! podman container exists "$C"; then
  podman run -d --name "$C" --network "$NET" --restart unless-stopped \
    -e MYSQL_ROOT_PASSWORD="$ROOTPW" \
    -v "$VOLUME:/var/lib/mysql" \
    "$IMAGE" \
    --character-set-server=utf8mb4 --collation-server=utf8mb4_bin \
    --log-bin-trust-function-creators=1 --skip-log-bin \
    --innodb-buffer-pool-size=256M --innodb-doublewrite=OFF
fi

# root credentials for clients exec'd in the container (also used by the tests)
podman exec -i "$C" sh -c 'umask 077; cat > /root/.my.cnf' <<EOF
[client]
user=root
password=$ROOTPW
EOF
until podman exec "$C" mysql -e 'select 1' >/dev/null 2>&1; do sleep 2; done
sql(){ podman exec -i "$C" mysql -N -B "$@"; }

# Test data, durability not needed: don't flush the redo log at every commit. The dump
# has one INSERT per row (autocommit), so this is what makes a restore take seconds
# instead of minutes. Dynamic, so it also applies to an existing container.
sql -e "SET PERSIST innodb_flush_log_at_trx_commit = 0"

sql <<EOF
CREATE USER IF NOT EXISTS 'zabbix'@'%' IDENTIFIED BY '$PW';
ALTER USER 'zabbix'@'%' IDENTIFIED BY '$PW';
EOF

seed(){ # $1 = db
  local db=$1 rt=triggers
  [ -n "$(sql -e "show tables from $db like 'trigger_rtdata'")" ] && rt=trigger_rtdata
  sql "$db" <<EOF
SET @trg := (SELECT MIN(triggerid) FROM triggers WHERE flags = 0);
SET @itm := (SELECT MIN(itemid) FROM items WHERE value_type = 0);
UPDATE $rt SET value = 1, lastchange = 1764000000, error = 'seed'
 WHERE triggerid IN (SELECT triggerid FROM (SELECT triggerid FROM $rt ORDER BY triggerid LIMIT 3) t);
INSERT INTO events (eventid,source,object,objectid,clock,value,acknowledged,ns,name,severity)
  VALUES (1,0,0,@trg,1764000000,1,0,0,'seed problem',3);
INSERT INTO problem (eventid,source,object,objectid,clock,ns,name,severity)
  VALUES (1,0,0,@trg,1764000000,0,'seed problem',3);
INSERT INTO history (itemid,clock,value,ns) VALUES
  (@itm,1764000000,1,0),(@itm,1764000060,2,0),(@itm,1764000120,3,0);
INSERT INTO task (taskid,type,status,clock) VALUES (1,1,1,1764000000),(2,1,1,1764000000);
INSERT INTO task_data (taskid,type,data,parent_taskid) VALUES (1,0,'seed',1);
INSERT INTO task_result (taskid,status,parent_taskid,info) VALUES (2,1,2,'seed');
EOF
  if [ "$rt" == trigger_rtdata ]; then   # Zabbix 8.0+ runtime tables
    sql "$db" <<EOF
INSERT INTO history_json (itemid,clock,ns,value) SELECT MIN(itemid),1764000000,0,'{"seed":1}' FROM items;
INSERT INTO cep_window (cep_windowid,cep_ruleid,group_by,tags,tags_value,created_at) VALUES (1,1,0,'','',1764000000);
INSERT INTO cep_window_event (cep_windowid,eventid,event_index) VALUES (1,1,0);
INSERT INTO dpop_jti_cache (jti,expires_at) VALUES ('11111111-1111-1111-1111-111111111111',1764000000);
EOF
  fi
}

for v in $VERS; do
  V=$(dot "$v"); db=zabbix$v
  if [[ " $RESET " == *" $v "* ]]; then
    echo "[$V] reset"; sql -e "DROP DATABASE IF EXISTS $db"
  fi
  # 5.0's indexes exceed InnoDB's 3072-byte key limit with utf8mb4
  cs=utf8mb4; [ "$v" -lt 60 ] && cs=utf8mb3
  sql -e "CREATE DATABASE IF NOT EXISTS $db CHARACTER SET $cs COLLATE ${cs}_bin; GRANT ALL ON $db.* TO 'zabbix'@'%';"
  if [ -n "$(sql "$db" -e "show tables like 'users'")" ]; then
    echo "[$V] schema already loaded"; continue
  fi
  echo "[$V] loading schema"
  # 5.0's host_inventory exceeds the 8126-byte InnoDB row limit: strict mode off makes it a warning
  pre=""; [ "$v" -lt 60 ] && pre="SET SESSION innodb_strict_mode=OFF;"
  # shellcheck disable=SC2016  # $f is expanded inside the zabbix image
  podman run --rm --entrypoint /bin/sh "docker.io/zabbix/zabbix-server-mysql:alpine-$V-latest" -c \
    'f=$(find /usr/share/doc/zabbix-server-mysql -name create.sql.gz | head -1); echo "using $f" >&2; cat "$f"' \
    | podman exec -i "$C" sh -c "{ echo \"$pre\"; gunzip -c; } | mysql $db" \
    || { echo "[$V] ERROR loading schema, dropping $db" >&2; sql -e "DROP DATABASE $db"; exit 1; }
  if [ "$SEED" == yes ]; then echo "[$V] seeding runtime data"; seed "$db"; fi
  echo "[$V] dbversion: $(sql "$db" -e 'select mandatory from dbversion limit 1')"
done
