## Releasing a new version

Example for version `0.9.15`; replace it with the version being released.

### Before merging

Changes reach `master` through a pull request:

* CI must be green: ShellCheck and the backup/restore tests
  ([`TESTING.md`](TESTING.md)), which run on every pull request touching `zabbix-dump` or
  `tests/`.
* If the table list was regenerated with [`get-table-list.pl`](get-table-list.pl), every new
  table must be classified (`SCHEMAONLY` or not) and the labs in `tests/` must cover the new
  Zabbix version (`VERS` in `tests/mysql-lab.sh`, `tests/pg-lab.sh` and the workflow matrix).
* In the release commit (last commit of the pull request):
  * bump `VERSION=` at the top of `zabbix-dump`;
  * rename the `**Unreleased**` entry of the version history in `README.md` to
    `**0.9.15 (YYYY-MM-DD)**`.

### Merge

Merge with **"Create a merge commit"** (not squash), so that the individual commits and their
`fixes #NN` references end up on `master`.

### After merging

* Tag the merge commit on `master`:

  ```bash
  git switch master && git pull
  git tag v0.9.15 && git push origin v0.9.15
  ```

  (or let GitHub create the tag on `master` when publishing the release below)

* Add the release at https://github.com/npotorino/zabbix-backup/releases/new, tag `v0.9.15`,
  title `v0.9.15`:

  ```markdown
  **Summary of main changes**

  This release fixes ...

  ### Direct download

  [zabbix-dump](https://raw.githubusercontent.com/npotorino/zabbix-backup/v0.9.15/zabbix-dump) (v0.9.15)

  ### Changelog

  Please see the [version history in the README](https://github.com/npotorino/zabbix-backup/blob/v0.9.15/README.md#version-history).

  ### Thanks!
  - @username
  ```

* Check that the download link of the release works and that
  `./zabbix-dump --version` prints the new version.

### Announcements (optional)

* https://www.linkedin.com/groups/161448

  > **New version x.x.x of zabbix-dump**
  >
  > zabbix-dump is a Linux bash script for backing up the Zabbix configuration by saving MySQL or PostgreSQL database tables into a compressed file.
  > Tables holding configuration data will be fully backed up. For mass data tables (events, history, trends, ...) only the table schema is stored without any data (to keep the backup small).
  >
  > Overview: https://github.com/npotorino/zabbix-backup/blob/master/README.md
  > Latest release: https://github.com/npotorino/zabbix-backup/releases/latest

* https://www.xing.com/communities/forums/100845147

  > **Neue Version x.x.x von zabbix-dump**
  >
  > zabbix-dump ist ein Linux-Bash-Skript zum Backup der Zabbix-Konfiguration durch Sicherung der MySQL- bzw. PostgreSQL-Datenbanktabellen in eine komprimierte Datei.
  > Es sichert Konfigurationsdaten komplett, bei Tabellen mit Massendaten (Historie, Events, Trends etc.) jedoch nur das "leere" Datenbankschema (um das Backup zu minimieren).
  >
  > Übersicht: https://github.com/npotorino/zabbix-backup/blob/master/README.md
  > Neueste Version: https://github.com/npotorino/zabbix-backup/releases/latest
