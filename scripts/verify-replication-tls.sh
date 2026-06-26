#!/usr/bin/env bash
#
# verify-replication-tls.sh
# One-shot health check for AWS RDS -> on-prem MySQL replication over TLS.
#
# Usage:
#   ./verify-replication-tls.sh                 # uses local socket / ~/.my.cnf
#   MYSQL_PWD=secret ./verify-replication-tls.sh -u admin -h 127.0.0.1
#
# Exit codes:
#   0  replication is running AND encrypted (Source_SSL_Allowed: Yes)
#   1  replication running but NOT encrypted  (plaintext over the wire)
#   2  replication not running / not configured / query failed
#
set -euo pipefail

MYSQL_BIN="${MYSQL_BIN:-mysql}"
MYSQL_ARGS=("$@")

# --- pull replica status ----------------------------------------------------
status="$("$MYSQL_BIN" "${MYSQL_ARGS[@]}" -e 'SHOW REPLICA STATUS\G' 2>/dev/null \
  || "$MYSQL_BIN" "${MYSQL_ARGS[@]}" -e 'SHOW SLAVE STATUS\G' 2>/dev/null \
  || true)"

if [[ -z "$status" ]]; then
  echo "ERROR: no replica status returned (not a replica, or no privileges)." >&2
  exit 2
fi

field() { awk -F': ' -v k="$1" '$1 ~ "^[[:space:]]*"k"$" {print $2; exit}' <<<"$status" | tr -d '[:space:]'; }

ssl_allowed="$(field 'Source_SSL_Allowed')";        [[ -z "$ssl_allowed" ]] && ssl_allowed="$(field 'Master_SSL_Allowed')"
ssl_verify="$(field 'Source_SSL_Verify_Server_Cert')"; [[ -z "$ssl_verify" ]] && ssl_verify="$(field 'Master_SSL_Verify_Server_Cert')"
ssl_ca="$(field 'Source_SSL_CA_File')";             [[ -z "$ssl_ca" ]] && ssl_ca="$(field 'Master_SSL_CA_File')"
io_running="$(field 'Replica_IO_Running')";         [[ -z "$io_running" ]] && io_running="$(field 'Slave_IO_Running')"
sql_running="$(field 'Replica_SQL_Running')";       [[ -z "$sql_running" ]] && sql_running="$(field 'Slave_SQL_Running')"
lag="$(field 'Seconds_Behind_Source')";             [[ -z "$lag" ]] && lag="$(field 'Seconds_Behind_Master')"
io_err="$(awk -F': ' '/Last_IO_Error:/{sub(/^[^:]*: /,""); print; exit}' <<<"$status")"

# --- report -----------------------------------------------------------------
echo "==== Replication TLS check ===="
printf '  IO running        : %s\n'  "${io_running:-?}"
printf '  SQL running       : %s\n'  "${sql_running:-?}"
printf '  Seconds behind    : %s\n'  "${lag:-?}"
printf '  SSL allowed       : %s\n'  "${ssl_allowed:-?}"
printf '  Verify server cert: %s\n'  "${ssl_verify:-?}"
printf '  SSL CA file       : %s\n'  "${ssl_ca:-<none>}"
[[ -n "${io_err// }" ]] && printf '  Last IO error     : %s\n' "$io_err"
echo "==============================="

# --- verdict ----------------------------------------------------------------
if [[ "$io_running" != "Yes" || "$sql_running" != "Yes" ]]; then
  echo "RESULT: replication is NOT running. Investigate before touching TLS." >&2
  exit 2
fi

if [[ "$ssl_allowed" == "Yes" ]]; then
  if [[ "$ssl_verify" != "Yes" ]]; then
    echo "RESULT: encrypted, but server cert is NOT verified (MITM-exposed). Set SOURCE_SSL_VERIFY_SERVER_CERT=1."
  fi
  echo "RESULT: OK — replication is running and encrypted."
  exit 0
else
  echo "RESULT: replication runs in PLAINTEXT (Source_SSL_Allowed: No). Enable TLS — see docs/runbook-enable-tls.md." >&2
  exit 1
fi
