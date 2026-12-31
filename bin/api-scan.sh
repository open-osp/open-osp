#!/bin/bash
#
# api-scan.sh - run the OpenOSP API / security / role checks
#
# Runs INSIDE the db container, and checks only that container's database.
# From the folder of each OpenOSP deployment:
#
#   docker compose exec db bash bin/api-scan.sh
#
# or use "./openosp apiscan", which adds each report to one file in your home folder.
#
# The deployment's folder is mounted in the container as /code, so the report is
# saved there. Signs in with DB_ADMIN_USER and DB_ADMIN_PASSWORD from local.env
# (created by ./openosp dbadmin).
#
# Read-only: every statement sent is a SELECT, EXPLAIN, SHOW or a session-only SET,
# and every connection is set to read-only, so the database refuses any change.
# Query 10 (full details of one role) is left out on purpose.
# Queries 1 and 11 read the big log table. Each one runs only if its EXPLAIN
# uses the datetime index and estimates fewer than MAX_ROWS rows.

set -euo pipefail
umask 077                       # output is readable only by the user running this

MAX_ROWS=1000000                # skip a log query at or above this estimate
TIME_LIMIT=60                   # seconds before the database stops any one query

ENV_FILE="local.env"

OUT_DIR="."

usage() {
  cat <<EOF
Usage: docker compose exec db bash bin/api-scan.sh [options]

Run it from the OpenOSP folder. It checks the database of that db container.

  -o DIR     folder for the output file          (default: current folder)
             "-o -" prints the report instead of saving it
  -h         show this help

Signs in with DB_ADMIN_USER and DB_ADMIN_PASSWORD from local.env.
EOF
}

while getopts ":o:h" opt; do
  case "$opt" in
    o) OUT_DIR=$OPTARG ;;
    h) usage; exit 0 ;;
    :) echo "Option -$OPTARG needs a value." >&2; usage >&2; exit 2 ;;
    *) echo "Unknown option: -$OPTARG" >&2; usage >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
if [ $# -gt 0 ]; then
  echo "Unexpected: $*" >&2; exit 2
fi

if [ ! -f /.dockerenv ]; then
  echo "This script runs inside the db container. From the OpenOSP folder, use:" >&2
  echo "  docker compose exec db bash bin/api-scan.sh" >&2; exit 2
fi
if ! CLIENT=$(command -v mariadb || command -v mysql); then
  echo "No mariadb or mysql command in this container. Is it the db container? Nothing was run." >&2; exit 2
fi

# Read one setting from local.env, in a subshell so nothing else leaks into this script.
env_setting() {
  ( set +u; unset "$1"; . "./$ENV_FILE" > /dev/null; printf '%s' "${!1}" )
}

if [ ! -r "$ENV_FILE" ]; then
  echo "Can't read $ENV_FILE in $PWD. Nothing was run." >&2; exit 2
fi
DB_USER=$(env_setting DB_ADMIN_USER)
DB_PASSWORD=$(env_setting DB_ADMIN_PASSWORD)
if [ -z "$DB_USER" ] || [ -z "$DB_PASSWORD" ]; then
  echo "DB_ADMIN_USER or DB_ADMIN_PASSWORD is not set in $ENV_FILE." >&2
  echo "Run ./openosp dbadmin on the host to create them. Nothing was run." >&2; exit 2
fi
[ "$OUT_DIR" = - ] || { [ -d "$OUT_DIR" ] && [ -w "$OUT_DIR" ]; } || { echo "Can't write to folder: $OUT_DIR" >&2; exit 2; }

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

# How OSCAR decides who can sign in (used by queries 2 and 8):
#   Web login:  refused if the provider is inactive (status 0), or if b_ExpireSet
#               is 1 and the expiry date is missing or has been reached.
#   SOAP login: refused only if there is an expiry date and it has been reached.
#               It ignores b_ExpireSet and the provider's status.

TITLE_2="Admin accounts, whether they can sign in, flagged"
sql_2() { cat <<'SQL'
SELECT r.provider_no, p.last_name, p.first_name, p.provider_type, p.ohip_no,
       CASE p.status WHEN '1' THEN 'Active' WHEN '0' THEN 'Inactive' ELSE COALESCE(p.status, '(none)') END AS provider_status,
       pr.primary_role, s.security_no, s.user_name, s.b_ExpireSet, s.date_ExpireDate,
       CASE WHEN p.status = '0' THEN 'Inactive'
            WHEN s.b_ExpireSet = 1 AND (s.date_ExpireDate IS NULL OR s.date_ExpireDate <= CURDATE()) THEN 'Expired'
            ELSE 'Can sign in' END AS login_status,
       r.lastUpdateDate AS admin_role_changed,
       tk.rest_tokens, tk.last_token,
       CONCAT_WS(', ',
         IF(tk.rest_tokens > 0, 'REST tokens', NULL),
         IF(p.provider_type = 'doctor' AND pr.primary_role = 'admin', 'vendor-style setup', NULL),
         IF(p.provider_type = 'doctor' AND COALESCE(p.ohip_no, '') = '', 'doctor type, no billing no.', NULL),
         IF(CONCAT_WS(' ', s.user_name, p.last_name, p.first_name) REGEXP 'cortico|wtw|waive|api|bot|auto|integr|test|vendor|support|oscar', 'name match', NULL),
         IF(r.lastUpdateDate >= NOW() - INTERVAL 90 DAY, 'admin granted/changed <90d', NULL)
       ) AS flags,
       CASE WHEN s.date_ExpireDate <= CURDATE() THEN 'Expired' ELSE 'Can sign in' END AS soap_login_status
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
ORDER BY (flags = ''), (login_status <> 'Can sign in' AND soap_login_status <> 'Can sign in'), (p.status = '1') DESC, r.provider_no;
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
       MAX(CASE WHEN p.status = '0' THEN 0
                WHEN s.b_ExpireSet = 1 AND (s.date_ExpireDate IS NULL OR s.date_ExpireDate <= CURDATE()) THEN 0
                ELSE 1 END) AS can_sign_in,
       GROUP_CONCAT(DISTINCT ur.role_name ORDER BY ur.role_name) AS roles,
       pr.primary_role,
       MAX(ur.role_name = 'admin') AS has_admin,
       (SELECT COUNT(*) FROM secObjPrivilege op WHERE op.roleUserGroup = p.provider_no AND op.objectName NOT LIKE '%$%') AS user_overrides,
       MAX(CASE WHEN s.date_ExpireDate <= CURDATE() THEN 0 ELSE 1 END) AS can_sign_in_soap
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

first_error() {   # the first ERROR line, or the first line if there is none (clients may warn first)
  grep -m 1 '^ERROR' "$WORK/err" || head -n 1 "$WORK/err"
}

db() {   # SQL on stdin; tab-separated output with headers. Extra options in "$@".
  # MYSQL_PWD keeps the password out of the process list. If the read-only setting
  # is refused, the client stops without running anything.
  MYSQL_PWD=$DB_PASSWORD "$CLIENT" --no-defaults --protocol=TCP --connect-timeout=10 \
    --init-command="SET SESSION TRANSACTION READ ONLY" \
    --default-character-set=utf8 -h 127.0.0.1 -P 3306 -u "$DB_USER" --batch "$@"
}

clean() {   # make query results on stdin safe to view in a terminal or paste in a spreadsheet
  # Some values can be set by outsiders (such as the IP, from X-Forwarded-For).
  # Remove control characters, then put a ' before any value a spreadsheet could
  # read as a formula. Plain numbers are left alone.
  LC_ALL=C tr -d '\000-\010\013-\037\177' |
    LC_ALL=C sed $'s/\xc2[\x80-\x9f]//g' |
    LC_ALL=C awk 'BEGIN { FS = OFS = "\t" }
      { for (i = 1; i <= NF; i++)
          if ($i ~ /^ *["=+@-]/ && $i !~ /^-?[0-9]+(\.[0-9]+)?$/) $i = "\047" $i
        print }'
}

say()  { printf '%s\n' "$*" >> "$OUT"; }
note() { SUMMARY="$SUMMARY
$1"; printf '  %s\n' "$1"; }

run_query() {   # run_query NUMBER
  local n=$1 rows start
  start=$SECONDS
  if { printf '%s\n' "$LIMIT_SQL"; "sql_$n"; } | db "$DB" > "$WORK/out" 2> "$WORK/err"; then
    rows=$(awk 'END { print (NR > 0 ? NR - 1 : 0) }' "$WORK/out")
    say "STATUS: OK, $rows row(s), $((SECONDS - start))s"
    say ""
    clean < "$WORK/out" >> "$OUT"
    note "query $n: OK, $rows row(s)"
  else
    say "STATUS: ERROR"
    cat "$WORK/err" >> "$OUT"
    note "query $n: ERROR - $(first_error)"
    PROBLEMS=1
  fi
}

run_log_query() {   # run_log_query NUMBER - EXPLAIN first, run only if it passes
  local n=$1 found key rows why=""
  if ! { printf 'EXPLAIN '; "sql_$n"; } | db "$DB" > "$WORK/explain" 2> "$WORK/err"; then
    why="EXPLAIN failed: $(first_error)"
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

stop() { echo "$1. Nothing was run." >&2; exit 2; }

find_database() {   # sets DB, or stops
  local list
  list=$(echo "SELECT table_schema FROM information_schema.tables
      WHERE LOWER(table_name) = 'secuserrole' ORDER BY table_schema;" | db -N 2> "$WORK/err") ||
    stop "Could not connect as $DB_USER: $(first_error)"
  case $(printf '%s' "$list" | grep -c .) in
    0) stop "No OSCAR database found (no secUserRole table visible to $DB_USER)" ;;
    1) DB=$list ;;
    *) stop "Several OSCAR databases found: $(echo $list)" ;;
  esac
}

# ------------------------------------------------------------------- main ---

find_database

SERVER=$(hostname)
if [ "$OUT_DIR" = - ]; then
  exec 3>&1 1>&2                # keep stdout for the report; progress goes to stderr
  OUT="$WORK/report"
else
  OUT="$OUT_DIR/oscar_api_check_${SERVER}_$(date +%Y-%m-%d_%H%M%S).txt"
fi
SUMMARY=""
PROBLEMS=0

: > "$OUT" || exit 2
# The container runs as root: give the report to the owner of the folder it is in.
chown "$(stat -c '%u:%g' "$OUT_DIR" 2> /dev/null)" "$OUT" 2> /dev/null || true

clinic=$(echo 'SELECT clinic_name FROM clinic LIMIT 1;' | db -N "$DB" 2> /dev/null | clean) || clinic=""
version=$(echo 'SELECT VERSION();' | db -N 2> /dev/null) || version="unknown"
say "OSCAR API CHECK"
say "Container: $SERVER"
say "Clinic:    ${clinic:-(name not found)}"
say "Database:  $DB ($version)"
say "User:      $DB_USER"
say "Started:   $(date '+%Y-%m-%d %H:%M:%S %Z')"
say "Format:    tab-separated, first line of each result is the column names"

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

say ""
say "################################################################"
say "# RUN SUMMARY"
say "################################################################"
say "${SUMMARY#?}"
say ""
say "Finished: $(date '+%Y-%m-%d %H:%M:%S %Z')"

echo
[ "$PROBLEMS" -eq 0 ] || echo "Some items were skipped or failed: see above, or RUN SUMMARY at the end of the file."
if [ "$OUT_DIR" = - ]; then cat "$OUT" >&3; else echo "Saved: $OUT"; fi
exit "$PROBLEMS"
