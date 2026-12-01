#!/bin/bash
# Backup/restore check for zabbix-dump, run INSIDE a mysql-lab.sh or pg-lab.sh
# container (the engine is detected from the client available there):
#
#   check-restore.sh SRC_DB [extra zabbix-dump options]
#
# Dumps SRC_DB with /tmp/zabbix-dump (override with DUMP=...), restores it into
# SRC_DB_rst the way README.md documents it and checks that:
#  - the restore runs without any SQL error
#  - every table is restored
#  - SCHEMAONLY tables are empty and all other tables keep their row count
#    (changelog may grow by the few rows written by the trigger reset)
#  - no trigger is left in PROBLEM state
#  - TimescaleDB databases get their hypertables back
# PostgreSQL: pass -C to test the custom format (pg_restore + .post-restore.sql,
# and the .toc on TimescaleDB). Exits 1 if any check fails.
SRC=$1; shift
fail=0; custom=no
for a in "$@"; do [ "$a" == "-C" ] && custom=yes; done
RST=${SRC}_rst; DUMP=${DUMP:-/tmp/zabbix-dump}
OUT=/tmp/zbxbkp-test/$SRC$([ $custom == yes ] && echo -custom)
TSDIR=/zbx-lab/timescaledb               # written by pg-lab.sh
rm -rf "$OUT"; mkdir -p "$OUT"

if command -v mysql >/dev/null; then
  ENGINE=mysql
  q(){ mysql -N -B -D "$1" -e "$2"; }                    # q DB SQL
  CNF=$OUT/my.cnf   # the first "database=" line is what zabbix-dump uses; mysqldump rejects it in [client]
  { cat /root/.my.cnf; printf "[mysql]\ndatabase=%s\n" "$SRC"; } > "$CNF"; chmod 600 "$CNF"
  cs=$(q "$SRC" "select default_character_set_name from information_schema.schemata where schema_name='$SRC'")
  q "$SRC" "drop database if exists $RST; create database $RST character set $cs collate ${cs}_bin"
  DUMP_OPTS=(-t mysql -c "$CNF" -u root -s /var/run/mysqld/mysqld.sock)
else
  ENGINE=psql
  q(){ psql -U zabbix -X -q -At -d "$1" -c "$2"; }
  q postgres "drop database if exists $RST" 2>/dev/null
  q postgres "create database $RST owner zabbix encoding 'UTF8' template template0"
  # the dump creates schema public itself (pg_dump -n), so start without it
  q "$RST" "drop schema public"
  DUMP_OPTS=(-t psql -s /var/run/postgresql -u zabbix -d "$SRC")
fi
ts=no; [ $ENGINE == psql ] && [ -n "$(q "$SRC" "select 1 from pg_extension where extname='timescaledb'")" ] && ts=yes
echo "== $SRC ($ENGINE$([ $ts == yes ] && echo ', timescaledb')$([ $custom == yes ] && echo ', custom format'))"

bash "$DUMP" -Z -n -q "${DUMP_OPTS[@]}" -o "$OUT" "$@" > "$OUT/dump.log" 2>&1 \
  || { cat "$OUT/dump.log"; echo "DUMP FAILED"; echo "RESULT $SRC: FAIL"; exit 1; }
dumps=("$OUT"/zabbix_cfg_*.sql.gz); F=${dumps[0]}   # $OUT is emptied on every run: one dump only
echo "dump: $(basename "$F") $(du -h "$F" | cut -f1)"

T0=$(date +%s)
case $ENGINE/$custom in
  mysql/*)
    { [ "$cs" = utf8mb3 ] && echo "SET SESSION innodb_strict_mode=OFF;"; zcat "$F"; } | mysql "$RST" ;;
  psql/no)
    zcat "$F" | psql -U zabbix -X -q -v ON_ERROR_STOP=1 -d "$RST" ;;
  psql/yes)
    A=$OUT/archive.dump; zcat "$F" > "$A"
    LIST=(); [ $ts == yes ] && LIST=(--use-list="${F%.gz}.toc")
    pg_restore -U zabbix -d "$RST" --exit-on-error "${LIST[@]}" "$A" \
      && psql -U zabbix -X -q -v ON_ERROR_STOP=1 -d "$RST" -f "${F%.gz}.post-restore.sql" ;;
esac > "$OUT/restore.log" 2>&1
rc=$?
echo "restore rc=$rc in $(( $(date +%s) - T0 ))s"
[ $rc -ne 0 ] && { tail -5 "$OUT/restore.log"; fail=1; }

if [ $ts == yes ] && [ $rc -eq 0 ]; then   # README: rebuild the hypertables after the restore
  { q "$RST" "create extension if not exists timescaledb cascade" \
    && psql -U zabbix -X -q -v ON_ERROR_STOP=1 -d "$RST" -f "$TSDIR/$SRC.sql"; } > "$OUT/timescaledb.log" 2>&1 \
    || { tail -5 "$OUT/timescaledb.log"; fail=1; }
  h_src=$(q "$SRC" "select count(*) from timescaledb_information.hypertables")
  h_rst=$(q "$RST" "select count(*) from timescaledb_information.hypertables" 2>/dev/null)
  echo "hypertables: src=$h_src rst=$h_rst"; [ "$h_src" == "$h_rst" ] || fail=1
fi

if [ $ENGINE == mysql ]; then
  tables(){ q "$1" "select table_name from information_schema.tables where table_schema='$1' and table_type='BASE TABLE' order by 1"; }
else
  tables(){ q "$1" "select tablename from pg_tables where schemaname='public' order by 1"; }
fi
cnt(){ tables "$1" | while read -r t; do echo "$t $(q "$1" "select count(*) from $t")"; done; }
cnt "$SRC" > "$OUT/count_src"; cnt "$RST" > "$OUT/count_rst"
echo "tables: src=$(wc -l < "$OUT/count_src") rst=$(wc -l < "$OUT/count_rst")"

SO=$(sed '0,/^__DATA__$/d' "$DUMP" | tr -s " " | awk '$5=="SCHEMAONLY"{print $1}')
bad=0
while read -r t n; do
  r=$(awk -v t="$t" '$1==t{print $2}' "$OUT/count_rst")
  if echo "$SO" | grep -qx "$t"; then exp=0; else exp=$n; fi
  [ "$r" == "$exp" ] && continue
  if [ "$t" == changelog ] && [ -n "$r" ] && [ "$r" -ge "$n" ] && [ "$r" -le $(( n + 10 )) ]; then
    echo "  note: changelog src=$n rst=$r (rows written by the trigger reset)"; continue
  fi
  echo "  MISMATCH $t src=$n rst=${r:-missing} expected=$exp"; bad=1
done < "$OUT/count_src"
echo "row counts: $([ $bad = 0 ] && echo OK || echo FAIL)"; [ $bad = 0 ] || fail=1

TT=triggers; [ -n "$(tables "$RST" | grep -x trigger_rtdata)" ] && TT=trigger_rtdata
p_src=$(q "$SRC" "select count(*) from $TT where value=1"); p_rst=$(q "$RST" "select count(*) from $TT where value=1")
echo "PROBLEM triggers ($TT): src=$p_src rst=$p_rst"
[ "$p_rst" == 0 ] || fail=1

echo "RESULT $SRC: $([ $fail = 0 ] && echo PASS || echo FAIL)"
exit $fail
