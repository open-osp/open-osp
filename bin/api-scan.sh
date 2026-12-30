#!/usr/bin/env bash
#
# oscar_api_check.sh - run the OpenOSP API / security / role checks on one or
# more OSCAR databases and save all the results to one text file.
#
#   ./oscar_api_check.sh -p 3306                   one instance
#   ./oscar_api_check.sh -p 3306,3307,3308         several instances
#   ./oscar_api_check.sh -h                        all options
#
# Uses the mysql/mariadb command on this machine if there is one. If not, it uses
# the one inside the Docker container that publishes each port.
#
# Read-only: every statement sent is a SELECT, EXPLAIN, SHOW or a session-only SET.
# Query 10 (full details of one role) is left out on purpose.
# Queries 1 and 11 read the big log table. Each one runs only if its EXPLAIN
# uses the datetime index and estimates fewer than MAX_ROWS rows.

set -u
umask 077                       # output is readable only by the user running this

MAX_ROWS=1000000                # skip a log query at or above this estimate
TIME_LIMIT=60                   # seconds before the database stops any one query

DB_HOST=127.0.0.1
DB_USER=root
DB_NAME=""
PORTS=""
OUT_DIR="."

usage() {
  cat <<EOF
Usage: $(basename "$0") -p PORT[,PORT...] [options]

  -p PORTS   database port, or several separated by commas (required)
  -u USER    database user                       (default: $DB_USER)
  -H HOST    database host                       (default: $DB_HOST)
  -d NAME    database name                       (default: find it automatically)
  -o DIR     folder for the output file          (default: current folder)
  -h         show this help

You are asked for the password. If a port rejects it, you are asked again for
that port only.
EOF
}

while getopts ":p:u:H:d:o:h" opt; do
  case "$opt" in
    p) PORTS="$PORTS,$OPTARG" ;;
    u) DB_USER=$OPTARG ;;
    H) DB_HOST=$OPTARG ;;
    d) DB_NAME=$OPTARG ;;
    o) OUT_DIR=$OPTARG ;;
    h) usage; exit 0 ;;
    :) echo "Option -$OPTARG needs a value." >&2; usage >&2; exit 2 ;;
    *) echo "Unknown option: -$OPTARG" >&2; usage >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
if [ $# -gt 0 ]; then
  echo "Unexpected: $*  (separate ports with commas, no spaces)" >&2; exit 2
fi

PORTS=$(printf '%s' "$PORTS" | tr ',' ' ')
if [ -z "${PORTS// /}" ]; then usage >&2; exit 2; fi
for port in $PORTS; do
  case "$port" in
    *[!0-9]*) echo "Not a port number: $port" >&2; exit 2 ;;
  esac
done

USE_DOCKER=0
CONTAINER=""
if ! CLIENT=$(command -v mariadb || command -v mysql); then
  if ! command -v docker > /dev/null; then
    echo "No mysql, mariadb or docker command found on this machine. Nothing was run." >&2; exit 2
  fi
  if [ "$DB_HOST" != 127.0.0.1 ]; then
    echo "-H needs a mysql or mariadb command on this machine, and there isn't one. Nothing was run." >&2; exit 2
  fi
  if ! docker ps > /dev/null; then
    echo "Can't use Docker as this user (see the message above). Nothing was run." >&2; exit 2
  fi
  USE_DOCKER=1
  echo "No mysql command on this machine: using the one inside each database container."
fi
[ -d "$OUT_DIR" ] && [ -w "$OUT_DIR" ] || { echo "Can't write to folder: $OUT_DIR" >&2; exit 2; }

# ---------------------------------------------------------------- queries ---

TITLE_1="API and login activity in the last day (log table)"
sql_1() { cat <<'SQL'
SELECT l.provider_no, p.last_name, p.first_name, p.status AS provider_status,
       l.action, l.ip, COUNT(*) AS events, MIN(l.dateTime) AS first_seen, MAX(l.dateTime) AS last_seen
FROM log l FORCE INDEX (`datetime`)
LEFT JOIN provider p ON p.provider_no = l.provider_no
WHERE l.dateTime >= NOW() - INTERVAL 1 DAY
  AND l.action IN ('WS_LOGIN_SUCCESS', 'WS_LOGIN_FAILURE', 'log in')
GROUP BY l.provider_no, p.last_name, p.first_name, p.status, l.action, l.ip
ORDER BY events DESC;
SQL
}

TITLE_2="Admin accounts that can sign in, flagged"
sql_2() { cat <<'SQL'
SELECT r.provider_no, p.last_name, p.first_name, p.provider_type, p.ohip_no,
       CASE p.status WHEN '1' THEN 'Active' WHEN '0' THEN 'Inactive' ELSE COALESCE(p.status, '(none)') END AS provider_status,
       pr.primary_role, s.security_no, s.user_name, s.b_ExpireSet, s.date_ExpireDate,
       CASE WHEN s.date_ExpireDate IS NOT NULL AND s.date_ExpireDate <= CURDATE() THEN 'Expired' ELSE 'Can sign in' END AS login_status,
       r.lastUpdateDate AS admin_role_changed,
       tk.rest_tokens, tk.last_token,
       CONCAT_WS(', ',
         IF(tk.rest_tokens > 0, 'REST tokens', NULL),
         IF(p.provider_type = 'doctor' AND pr.primary_role = 'admin', 'vendor-style setup', NULL),
         IF(p.provider_type = 'doctor' AND COALESCE(p.ohip_no, '') = '', 'doctor type, no billing no.', NULL),
         IF(CONCAT_WS(' ', s.user_name, p.last_name, p.first_name) REGEXP 'cortico|wtw|waive|api|bot|auto|integr|test|vendor|support|oscar', 'name match', NULL),
         IF(r.lastUpdateDate >= NOW() - INTERVAL 90 DAY, 'admin granted/changed <90d', NULL)
       ) AS flags
FROM secUserRole r
JOIN provider p ON p.provider_no = r.provider_no
JOIN security s ON s.provider_no = r.provider_no
LEFT JOIN (SELECT pp.provider_no, GROUP_CONCAT(DISTINCT sr.role_name) AS primary_role
           FROM program_provider pp
           JOIN program pg ON pg.id = pp.program_id AND pg.name = 'OSCAR'
           LEFT JOIN secRole sr ON sr.role_no = pp.role_id
           GROUP BY pp.provider_no) pr ON pr.provider_no = r.provider_no
LEFT JOIN (SELECT providerNo, COUNT(*) AS rest_tokens, FROM_UNIXTIME(MAX(issued)) AS last_token
           FROM ServiceAccessToken GROUP BY providerNo) tk ON tk.providerNo = r.provider_no
WHERE r.role_name = 'admin'
ORDER BY (flags = ''), (login_status = 'Expired'), (p.status = '1') DESC, r.provider_no;
SQL
}

TITLE_3="REST clients, who authorized them, and whether their tokens are live"
sql_3() { cat <<'SQL'
SELECT c.id AS client_id, c.name AS client_name, c.uri,
       t.providerNo, p.last_name, p.first_name,
       CASE p.status WHEN '1' THEN 'Active' WHEN '0' THEN 'Inactive' ELSE COALESCE(p.status, '(none)') END AS provider_status,
       COUNT(t.id) AS tokens,
       SUM(t.lifetime = -1 OR t.issued + t.lifetime >= UNIX_TIMESTAMP()) AS live_tokens,
       FROM_UNIXTIME(MIN(t.issued)) AS first_issued,
       FROM_UNIXTIME(MAX(t.issued)) AS last_issued
FROM ServiceClient c
LEFT JOIN ServiceAccessToken t ON t.clientId = c.id
LEFT JOIN provider p ON p.provider_no = t.providerNo
GROUP BY c.id, c.name, c.uri, t.providerNo, p.last_name, p.first_name, p.status
ORDER BY last_issued DESC;
SQL
}

TITLE_4="Live REST tokens, with their expiry times"
sql_4() { cat <<'SQL'
SELECT c.name AS client_name, t.providerNo, p.last_name, p.first_name,
       FROM_UNIXTIME(t.issued) AS token_issued,
       CASE WHEN t.lifetime = -1 THEN 'Never' ELSE FROM_UNIXTIME(t.issued + t.lifetime) END AS token_expires,
       t.scopes
FROM ServiceAccessToken t
JOIN ServiceClient c ON c.id = t.clientId
LEFT JOIN provider p ON p.provider_no = t.providerNo
WHERE t.lifetime = -1 OR t.issued + t.lifetime >= UNIX_TIMESTAMP()
ORDER BY t.issued DESC;
SQL
}

TITLE_5="Security summary (Tab: Roles - summary)"
sql_5() { cat <<'SQL'
SELECT (SELECT COUNT(*) FROM secRole) AS roles,
       (SELECT COUNT(*) FROM secObjectName) AS security_objects,
       (SELECT CONCAT(COUNT(*), '-', LPAD(HEX(BIT_XOR(CRC32(LOWER(objectName)))), 8, '0')) FROM secObjectName) AS objects_fingerprint,
       (SELECT COUNT(*) FROM secObjPrivilege op LEFT JOIN secRole r ON r.role_name = op.roleUserGroup
         WHERE r.role_name IS NULL AND op.objectName NOT LIKE '%$%') AS user_override_rows,
       (SELECT COUNT(*) FROM secObjPrivilege WHERE objectName LIKE '%$%') AS patient_specific_rows,
       (SELECT COUNT(*) FROM queue) AS inbox_queues;
SQL
}

TITLE_6="Role fingerprints (Tab: Roles - fingerprints)"
sql_6() { cat <<'SQL'
SELECT op.roleUserGroup AS role_or_user,
       CASE WHEN r.role_name IS NOT NULL THEN 'role'
            WHEN p.provider_no IS NOT NULL THEN 'user override'
            ELSE 'unknown' END AS kind,
       COUNT(*) AS objects,
       SUM(COALESCE(op.priority, 0) > 0) AS priority_rows,
       SUM(op.objectName LIKE '\_admin%') AS admin_objects,
       CONCAT(COUNT(*), '-', LPAD(HEX(BIT_XOR(CRC32(CONCAT(LOWER(op.objectName), '=', op.privilege, '@', COALESCE(op.priority, 0))))), 8, '0')) AS fingerprint
FROM secObjPrivilege op
LEFT JOIN secRole r ON r.role_name = op.roleUserGroup
LEFT JOIN provider p ON p.provider_no = op.roleUserGroup
WHERE op.objectName NOT LIKE '%$%'
GROUP BY op.roleUserGroup, kind
ORDER BY kind, op.roleUserGroup;
SQL
}

TITLE_7="Rights given directly to users (Tab: Roles - user rights)"
sql_7() { cat <<'SQL'
SELECT op.roleUserGroup AS provider_no, p.last_name, p.first_name, op.objectName, op.privilege, op.priority
FROM secObjPrivilege op
LEFT JOIN secRole r ON r.role_name = op.roleUserGroup
LEFT JOIN provider p ON p.provider_no = op.roleUserGroup
WHERE r.role_name IS NULL AND op.objectName NOT LIKE '%$%'
ORDER BY op.roleUserGroup, op.objectName;
SQL
}

TITLE_8="Users and their roles (Tab: Roles - users)"
sql_8() { cat <<'SQL'
SELECT p.provider_no, p.last_name, p.first_name, p.provider_type,
       CASE p.status WHEN '1' THEN 'Active' WHEN '0' THEN 'Inactive' ELSE COALESCE(p.status, '(none)') END AS provider_status,
       MAX(s.date_ExpireDate IS NULL OR s.date_ExpireDate > CURDATE()) AS can_sign_in,
       GROUP_CONCAT(DISTINCT ur.role_name ORDER BY ur.role_name) AS roles,
       pr.primary_role,
       MAX(ur.role_name = 'admin') AS has_admin,
       (SELECT COUNT(*) FROM secObjPrivilege op WHERE op.roleUserGroup = p.provider_no AND op.objectName NOT LIKE '%$%') AS user_overrides
FROM provider p
JOIN security s ON s.provider_no = p.provider_no
LEFT JOIN secUserRole ur ON ur.provider_no = p.provider_no
LEFT JOIN (SELECT pp.provider_no, GROUP_CONCAT(DISTINCT sr.role_name) AS primary_role
           FROM program_provider pp
           JOIN program pg ON pg.id = pp.program_id AND pg.name = 'OSCAR'
           LEFT JOIN secRole sr ON sr.role_no = pp.role_id
           GROUP BY pp.provider_no) pr ON pr.provider_no = p.provider_no
GROUP BY p.provider_no, p.last_name, p.first_name, p.provider_type, p.status, pr.primary_role
ORDER BY has_admin DESC, provider_status, p.last_name;
SQL
}

TITLE_9="Inbox queues (Tab: Roles - queues)"
sql_9() { cat <<'SQL'
SELECT q.id, q.name,
       (SELECT COUNT(*) FROM secObjPrivilege op WHERE op.objectName = CONCAT('_queue.', q.id)) AS privilege_rows
FROM queue q
ORDER BY q.id;
SQL
}

TITLE_11="Unexpected REST activity in the last day (log table)"
sql_11() { cat <<'SQL'
SELECT CASE WHEN l.content LIKE '%/ws/services/%' THEN 'OAuth REST'
            WHEN l.content LIKE '%/ws/rs/%' THEN 'Browser REST'
            ELSE 'Other' END AS api,
       l.action, l.ip, COUNT(*) AS calls,
       MIN(l.dateTime) AS first_seen, MAX(l.dateTime) AS last_seen
FROM log l FORCE INDEX (`datetime`)
WHERE l.dateTime >= NOW() - INTERVAL 1 DAY
  AND l.action LIKE 'REST WS:%'
  AND (l.content LIKE '%/ws/services/%'
       OR l.action LIKE 'REST WS: FAILURE:%'
       OR l.action = 'REST WS: NOT AUTHORIZED'
       OR l.action IN (
         'REST WS: AllergyService.getCurrentAllergies',         'REST WS: ConsultationWebService.createConsultation',         'REST WS: ConsultationWebService.getEReferAttachments',         'REST WS: ConsultationWebService.getProfessionalSpecialist',
         'REST WS: ConsultationWebService.importEconsult',         'REST WS: ConsultationWebService.updateConsultation',         'REST WS: DemographicMergeService.getMergedDemographicIds',         'REST WS: DemographicService.getBasicDemographicData',
         'REST WS: DemographicService.getDemographicSummary',         'REST WS: DiseaseRegistryService.getDiseaseRegistry',         'REST WS: DocumentService.saveDocumentToDemographic',         'REST WS: LabService.getHl7LabsByDemographicNo',
         'REST WS: MeasurementService.getMeasurements',         'REST WS: OscarJobService.getCurrentlyAvailableJobTypes',         'REST WS: PersonaService.getMyRights',         'REST WS: PharmacyService.addPharmacy',
         'REST WS: PharmacyService.getPharmacies',         'REST WS: PharmacyService.getPharmacy',         'REST WS: PharmacyService.removePharmacy',         'REST WS: PharmacyService.updatePharmacy',
         'REST WS: PreventionService.getCurrentPreventions',         'REST WS: PreventionService.getImmunizations',         'REST WS: ProductDispensingService.getAllDrugProductsGroupedByCode',         'REST WS: ProductDispensingService.getDispensingStatus',
         'REST WS: ProductDispensingService.helloWorld',         'REST WS: ProviderService.getBadRequest',         'REST WS: ProviderService.getProviderAsJSON',         'REST WS: ProviderService.getProviders',
         'REST WS: ProviderService.getRecentDemographicsViewed',         'REST WS: RecordUxService.getAllergies',         'REST WS: RecordUxService.getPreventions',         'REST WS: ReportingService.getAsPatientList',
         'REST WS: ReportingService.getDemographicSetByName',         'REST WS: ResourceService.getNotificationsNumber',         'REST WS: ResourceService.isK2AActive',         'REST WS: RxWebService.getAllDrugs',
         'REST WS: RxWebService.getArchivedDrugs',         'REST WS: RxWebService.getCurrentDrugs',         'REST WS: RxWebService.getDocumentCategories',         'REST WS: RxWebService.getLongtermDrugs',
         'REST WS: RxWebService.print',         'REST WS: RxWebService.watermark',         'REST WS: ScheduleService.fetchMonthlyData',         'REST WS: ScheduleService.getAppointmentReasons',
         'REST WS: ScheduleService.listAppointmentsByPeriodProvider',         'REST WS: ScheduleService.listProviderAppointmentCounts',         'REST WS: ScheduleService.listProviderApptsForPeriod',         'REST WS: ScheduleService.updateAppointment',
         'REST WS: ScheduleService.updateAppointmentType',         'REST WS: StatusService.checkIfAuthed',         'REST WS: TicklerWebService.getMyTicklers'))
GROUP BY api, l.action, l.ip
ORDER BY calls DESC
LIMIT 200;
SQL
}

# ---------------------------------------------------------------- helpers ---

WORK=$(mktemp -d) || exit 2
trap 'rm -rf "$WORK"' EXIT
trap 'echo; echo "Stopped. Partial results: ${OUT:-none}" >&2; exit 130' INT TERM

ask_password() {   # ask_password PROMPT -> writes a private client config file
  local pw
  printf '%s' "$1" >&2
  IFS= read -rs pw || { echo >&2; echo "No password given." >&2; return 1; }
  echo >&2
  printf '%s' "$pw" > "$WORK/password"
  pw=${pw//\\/\\\\}; pw=${pw//\"/\\\"}
  printf '[client]\npassword="%s"\n' "$pw" > "$WORK/client.cnf"
}

db() {   # SQL on stdin; tab-separated output with headers. Extra options in "$@".
  if [ "$USE_DOCKER" -eq 1 ]; then
    # "-e MYSQL_PWD" with no value passes it from the environment, so the
    # password never appears in the process list.
    MYSQL_PWD=$(cat "$WORK/password") docker exec -i -e MYSQL_PWD "$CONTAINER" \
      "$CLIENT" --no-defaults --protocol=TCP --connect-timeout=10 \
      --default-character-set=utf8 -h 127.0.0.1 -P "$INNER_PORT" -u "$DB_USER" --batch "$@"
    return
  fi
  "$CLIENT" --defaults-file="$WORK/client.cnf" --protocol=TCP --connect-timeout=10 \
    --default-character-set=utf8 -h "$DB_HOST" -P "$port" -u "$DB_USER" --batch "$@"
}

say()  { printf '%s\n' "$*" >> "$OUT"; }
note() { SUMMARY="$SUMMARY
port $port  $1"; printf '  %s\n' "$1"; }

run_query() {   # run_query NUMBER
  local n=$1 rows start
  start=$SECONDS
  if { printf '%s\n' "$LIMIT_SQL"; "sql_$n"; } | db "$DB" > "$WORK/out" 2> "$WORK/err"; then
    rows=$(awk 'END { print (NR > 0 ? NR - 1 : 0) }' "$WORK/out")
    say "STATUS: OK, $rows row(s), $((SECONDS - start))s"
    say ""
    cat "$WORK/out" >> "$OUT"
    note "query $n: OK, $rows row(s)"
  else
    say "STATUS: ERROR"
    cat "$WORK/err" >> "$OUT"
    note "query $n: ERROR - $(head -n 1 "$WORK/err")"
    PROBLEMS=1
  fi
}

run_log_query() {   # run_log_query NUMBER - EXPLAIN first, run only if it passes
  local n=$1 found key rows why=""
  if ! { printf 'EXPLAIN '; "sql_$n"; } | db "$DB" > "$WORK/explain" 2> "$WORK/err"; then
    why="EXPLAIN failed: $(head -n 1 "$WORK/err")"
  else
    # Find the columns by name: their order differs between MySQL and MariaDB.
    found=$(awk -F '\t' '
      NR == 1 { for (i = 1; i <= NF; i++) c[$i] = i; next }
      $c["table"] == "l" { print $c["key"], $c["rows"]; exit }' "$WORK/explain")
    key=${found%% *}; rows=${found##* }
    case "$rows" in
      ''|*[!0-9]*) why="could not read a row estimate from EXPLAIN" ;;
      *) if [ "$(printf '%s' "$key" | tr 'A-Z' 'a-z')" != "datetime" ]; then
           why="EXPLAIN uses key '$key', not 'datetime'"
         elif [ "$rows" -ge "$MAX_ROWS" ]; then
           why="EXPLAIN estimates $rows rows (limit: under $MAX_ROWS)"
         fi ;;
    esac
    say "EXPLAIN CHECK:"
    cat "$WORK/explain" >> "$OUT"
    say ""
  fi
  if [ -n "$why" ]; then
    say "STATUS: SKIPPED - $why"
    note "query $n: SKIPPED - $why"
    PROBLEMS=1
    return
  fi
  say "EXPLAIN PASSED: key $key, about $rows rows"
  run_query "$n"
}

find_container() {   # sets CONTAINER, INNER_PORT and CLIENT for $port, or sets WHY and fails
  local names
  CONTAINER=""
  if ! names=$(docker ps --filter "publish=$port" --format '{{.Names}}' 2> "$WORK/err"); then
    WHY="docker ps failed: $(head -n 1 "$WORK/err")"; return 1
  fi
  case $(printf '%s' "$names" | grep -c .) in
    0) WHY="no running Docker container publishes port $port"; return 1 ;;
    1) CONTAINER=$names ;;
    *) WHY="several containers publish port $port: $(echo $names)"; return 1 ;;
  esac
  # Lines look like "3306/tcp -> 0.0.0.0:3307"; the port inside can differ.
  INNER_PORT=$(docker port "$CONTAINER" 2> /dev/null |
    awk -v p="$port" '{ n = split($NF, a, ":"); if (a[n] == p) { sub("/.*", "", $1); print $1; exit } }')
  if [ -z "$INNER_PORT" ]; then
    WHY="could not read the port mapping of container $CONTAINER"; return 1
  fi
  if ! CLIENT=$(docker exec "$CONTAINER" sh -c 'command -v mariadb || command -v mysql' 2> /dev/null < /dev/null); then
    WHY="container $CONTAINER has no mysql or mariadb command (is it a database?)"; return 1
  fi
}

connect() {   # test the login; on a rejected password, ask once more for this port
  echo 'SELECT 1;' | db > /dev/null 2> "$WORK/err" && return 0
  grep -q 'ERROR 1045' "$WORK/err" || return 1
  ask_password "  Password rejected. Password for $DB_USER on port $port: " || return 1
  echo 'SELECT 1;' | db > /dev/null 2> "$WORK/err"
}

find_database() {   # sets DB, or sets WHY and fails
  local list
  if [ -n "$DB_NAME" ]; then DB=$DB_NAME; return 0; fi
  if ! list=$(echo "SELECT table_schema FROM information_schema.tables
      WHERE LOWER(table_name) = 'secuserrole' ORDER BY table_schema;" | db -N 2> "$WORK/err"); then
    WHY="could not list databases: $(head -n 1 "$WORK/err")"; return 1
  fi
  case $(printf '%s' "$list" | grep -c .) in
    0) WHY="no OSCAR database found (no secUserRole table visible to $DB_USER)"; return 1 ;;
    1) DB=$list ;;
    *) WHY="several OSCAR databases found: $(echo $list). Re-run this port with -d NAME"; return 1 ;;
  esac
}

# ------------------------------------------------------------------- main ---

ask_password "Password for $DB_USER: " || exit 2
cp "$WORK/client.cnf" "$WORK/first.cnf"
cp "$WORK/password" "$WORK/first.password"

SERVER=$(hostname)
[ "$DB_HOST" = 127.0.0.1 ] || SERVER=$DB_HOST
OUT="$OUT_DIR/oscar_api_check_${SERVER}_$(date +%Y-%m-%d_%H%M%S).txt"
SUMMARY=""
PROBLEMS=0

: > "$OUT" || exit 2
say "OSCAR API CHECK"
say "Server:  $SERVER"
say "Ports:   $(echo $PORTS)"
say "Started: $(date '+%Y-%m-%d %H:%M:%S %Z')"
say "Format:  tab-separated, first line of each result is the column names"

for port in $PORTS; do
  echo "Port $port"
  say ""
  say "################################################################"
  say "# INSTANCE: $SERVER port $port"
  cp "$WORK/first.cnf" "$WORK/client.cnf"
  cp "$WORK/first.password" "$WORK/password"

  WHY=""
  if [ "$USE_DOCKER" -eq 1 ] && ! find_container; then
    :   # WHY is set
  elif ! connect; then
    WHY="could not connect: $(head -n 1 "$WORK/err")"
  else
    find_database || true
  fi
  if [ -n "$WHY" ]; then
    say "################################################################"
    say ""
    say "STATUS: INSTANCE SKIPPED - $WHY"
    note "INSTANCE SKIPPED - $WHY"
    PROBLEMS=1
    continue
  fi

  clinic=$(echo 'SELECT clinic_name FROM clinic LIMIT 1;' | db -N "$DB" 2> /dev/null) || clinic=""
  version=$(echo 'SELECT VERSION();' | db -N 2> /dev/null) || version="unknown"
  say "# CLINIC:   ${clinic:-(name not found)}"
  [ -z "$CONTAINER" ] || say "# CONTAINER: $CONTAINER"
  say "# DATABASE: $DB ($version)"
  say "################################################################"

  # MariaDB and MySQL use different settings for the time limit.
  LIMIT_SQL=""
  case $(echo "SHOW VARIABLES WHERE Variable_name IN ('max_statement_time','max_execution_time');" | db -N 2> /dev/null) in
    *max_statement_time*) LIMIT_SQL="SET SESSION max_statement_time=$TIME_LIMIT;" ;;
    *max_execution_time*) LIMIT_SQL="SET SESSION max_execution_time=$((TIME_LIMIT * 1000));" ;;
    *) say ""; say "NOTE: this database version has no query time limit setting."
       note "NOTE: no query time limit available on this database version" ;;
  esac

  for n in 1 2 3 4 5 6 7 8 9 11; do
    title="TITLE_$n"
    say ""
    say "=== QUERY $n: ${!title} ==="
    case "$n" in
      1|11) run_log_query "$n" ;;
      *)    run_query "$n" ;;
    esac
  done
done

say ""
say "################################################################"
say "# RUN SUMMARY"
say "################################################################"
say "${SUMMARY#?}"
say ""
say "Finished: $(date '+%Y-%m-%d %H:%M:%S %Z')"

echo
[ "$PROBLEMS" -eq 0 ] || echo "Some items were skipped or failed: see above, or RUN SUMMARY at the end of the file."
echo "Saved: $OUT"
exit "$PROBLEMS"