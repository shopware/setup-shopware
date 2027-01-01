#!/usr/bin/env bash
set -euo pipefail

LOG_FILE="/tmp/setup-shopware-mysql.log"
RC_FILE="/tmp/setup-shopware-mysql.rc"
PID_FILE="/tmp/setup-shopware-mysql.pid"

now_ms() {
  local sec frac
  IFS='. ' read -r sec frac _ < /proc/uptime
  echo $((sec * 1000 + 10#${frac}0))
}

start_builtin() {
  local conf_dir="/etc/mysql/mysql.conf.d"
  if [ ! -d "$conf_dir" ]; then
    conf_dir="/etc/mysql/conf.d"
  fi

  sudo tee "${conf_dir}/99-setup-shopware-perf.cnf" >/dev/null <<'EOF'
[mysqld]
skip-log-bin
sync_binlog = 0
innodb_flush_log_at_trx_commit = 0
innodb_flush_log_at_timeout = 60
innodb_doublewrite = 0
innodb_file_per_table = 0
innodb_adaptive_hash_index = OFF
innodb_buffer_pool_size = 512M
innodb_buffer_pool_dump_at_shutdown = OFF
innodb_buffer_pool_load_at_startup = OFF
innodb_log_buffer_size = 64M
innodb_max_dirty_pages_pct = 90
innodb_max_dirty_pages_pct_lwm = 0
innodb_stats_persistent = OFF
innodb_checksum_algorithm = none
innodb_flush_sync = OFF
table_open_cache = 8000
table_definition_cache = 4000
performance_schema = OFF
tmpdir = /tmp/mysql-tmp
EOF

  sudo mkdir -p /tmp/mysql-tmp
  sudo mount -t tmpfs tmpfs /tmp/mysql-tmp -o size=512M,noatime,mode=1777
  sudo mv /var/lib/mysql /var/lib/mysql-old
  sudo mkdir /var/lib/mysql
  sudo mount -t tmpfs tmpfs /var/lib/mysql -o size=2G,noatime
  sudo -u mysql mysqld --datadir=/var/lib/mysql --default-time-zone=SYSTEM --initialize-insecure
  sudo systemctl start mysql
  mysql -u root -e "ALTER INSTANCE DISABLE INNODB REDO_LOG;" 2>/dev/null || true
}

start_external() {
  local net_args=()
  if [ "${USE_HOST_NETWORK:-false}" = "true" ]; then
    net_args=(--network host)
  else
    net_args=(-p 3306:3306)
  fi

  local extra_args=()
  case "$MYSQL_VERSION" in
    *mariadb*) ;;
    *)
      extra_args+=(
        --innodb-checksum-algorithm=none
        --innodb-flush-sync=OFF
      )
      ;;
  esac

  docker run \
    --name mysql \
    "${net_args[@]}" \
    -e MYSQL_ALLOW_EMPTY_PASSWORD=yes \
    -e MARIADB_ALLOW_EMPTY_ROOT_PASSWORD=yes \
    -e MYSQL_INITDB_SKIP_TZINFO=1 \
    -e MARIADB_INITDB_SKIP_TZINFO=1 \
    --tmpfs /var/lib/mysql:rw,noatime,size=2G \
    --tmpfs /tmp:rw,noatime,size=512M \
    -d \
    "$MYSQL_VERSION" \
    --skip-log-bin \
    --sync-binlog=0 \
    --innodb-flush-log-at-trx-commit=0 \
    --innodb-flush-log-at-timeout=60 \
    --innodb-doublewrite=0 \
    --innodb-file-per-table=0 \
    --innodb-adaptive-hash-index=OFF \
    --innodb-buffer-pool-size=512M \
    --innodb-buffer-pool-dump-at-shutdown=OFF \
    --innodb-buffer-pool-load-at-startup=OFF \
    --innodb-log-buffer-size=64M \
    --innodb-max-dirty-pages-pct=90 \
    --innodb-max-dirty-pages-pct-lwm=0 \
    --innodb-stats-persistent=OFF \
    --table-open-cache=8000 \
    --table-definition-cache=4000 \
    --performance-schema=OFF \
    "${extra_args[@]}"

  local admin_cmd client_cmd is_mariadb
  if docker exec mysql mariadb --version >/dev/null 2>&1; then
    admin_cmd="mariadb-admin"
    client_cmd="mariadb"
    is_mariadb=1
  else
    admin_cmd="mysqladmin"
    client_cmd="mysql"
    is_mariadb=0
  fi

  while ! docker exec mysql "$admin_cmd" ping -h 127.0.0.1 --silent >/dev/null 2>&1; do
    if [ "$(docker inspect -f '{{.State.Running}}' mysql)" != "true" ]; then
      echo "::error::MySQL container exited unexpectedly"
      docker logs mysql
      return 1
    fi
    sleep 0.2
  done

  if [ "$is_mariadb" -eq 0 ]; then
    docker exec mysql "$client_cmd" -u root -e "ALTER INSTANCE DISABLE INNODB REDO_LOG;" 2>/dev/null || true
  fi
}

START_TS=0
on_start_exit() {
  local rc=$?
  local end_ts
  end_ts=$(now_ms)
  echo "MySQL background startup finished in $((end_ts - START_TS))ms (exit=$rc)"
  echo "$rc" > "${RC_FILE}.tmp" && mv "${RC_FILE}.tmp" "$RC_FILE"
}

cmd_start() {
  START_TS=$(now_ms)
  trap on_start_exit EXIT

  if [ "$MYSQL_VERSION" = "builtin" ]; then
    start_builtin
  else
    start_external
  fi
}

cmd_wait() {
  local wait_start
  wait_start=$(now_ms)
  local pid=""
  if [ -f "$PID_FILE" ]; then
    pid=$(cat "$PID_FILE")
  fi

  while [ ! -f "$RC_FILE" ]; do
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
      sleep 0.1
      if [ ! -f "$RC_FILE" ]; then
        echo "::error::MySQL background startup process exited without writing status"
        [ -f "$LOG_FILE" ] && cat "$LOG_FILE"
        exit 1
      fi
      break
    fi
    sleep 0.1
  done

  local rc wait_end
  rc=$(cat "$RC_FILE")
  wait_end=$(now_ms)

  if [ "$rc" -ne 0 ]; then
    echo "::error::MySQL startup failed (exit=$rc)"
    [ -f "$LOG_FILE" ] && cat "$LOG_FILE"
    exit "$rc"
  fi

  echo "::group::MySQL startup log (waited $((wait_end - wait_start))ms)"
  [ -f "$LOG_FILE" ] && cat "$LOG_FILE"
  echo "::endgroup::"

  local settings_sql="
    SELECT @@version AS version, @@log_bin AS log_bin, @@innodb_flush_log_at_trx_commit AS trx_commit,
           @@innodb_doublewrite AS doublewrite, @@innodb_file_per_table AS file_per_table,
           @@innodb_adaptive_hash_index AS ahi, @@innodb_buffer_pool_size AS buffer_pool,
           @@innodb_stats_persistent AS stats_pers, @@performance_schema AS perf_schema, @@tmpdir AS tmpdir;
    SHOW STATUS LIKE 'Innodb_redo_log_enabled';
  "

  echo "::group::MySQL performance settings"
  if [ "$MYSQL_VERSION" = "builtin" ]; then
    mysql -u root -e "$settings_sql"
  elif docker exec mysql mariadb --version >/dev/null 2>&1; then
    docker exec mysql mariadb -u root -e "$settings_sql"
  else
    docker exec mysql mysql -u root -e "$settings_sql"
  fi
  echo "::endgroup::"
}

case "${1:-}" in
  start) cmd_start ;;
  wait) cmd_wait ;;
  *)
    echo "Usage: $0 {start|wait}" >&2
    exit 2
    ;;
esac
