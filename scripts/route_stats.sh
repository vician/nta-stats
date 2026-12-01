#!/usr/bin/env bash
set -euo pipefail

if [ $# -lt 1 ]; then
  echo "Usage: $0 <ROUTE_SHORT_NAME> [SERVICE_DATE YYYY-MM-DD]"
  echo "Example: $0 38D"
  echo "Example: $0 N2 2026-12-01"
  exit 1
fi

ROUTE_NAME="$1"
SERVICE_DATE="${2:-}"

# Basic SQL-safe escaping for single quotes
ROUTE_SAFE="${ROUTE_NAME//\'/\'\'}"
DATE_FILTER=""
if [ -n "${SERVICE_DATE}" ]; then
  DATE_SAFE="${SERVICE_DATE//\'/\'\'}"
  DATE_FILTER="AND t.service_date = '${DATE_SAFE}'"
  STOP_DATE_FILTER="AND d.service_date = '${DATE_SAFE}'"
else
  STOP_DATE_FILTER=""
fi

CONTAINER_NAME="${CONTAINER_NAME:-nta-poller}"
DB_PATH_CONTAINER="/app/data/nta_stats.db"
DB_PATH_LOCAL="data/nta_stats.db"

run_sql() {
  local sql="$1"
  if command -v podman >/dev/null 2>&1 && podman ps --format '{{.Names}}' | grep -q "^${CONTAINER_NAME}$"; then
    PODMAN_IGNORE_CGROUPSV1_WARNING=1 podman exec "${CONTAINER_NAME}" sqlite3 -header -column "${DB_PATH_CONTAINER}" "$sql"
  elif command -v docker >/dev/null 2>&1 && docker ps --format '{{.Names}}' | grep -q "^${CONTAINER_NAME}$"; then
    docker exec "${CONTAINER_NAME}" sqlite3 -header -column "${DB_PATH_CONTAINER}" "$sql"
  elif [ -f "${DB_PATH_LOCAL}" ]; then
    sqlite3 -header -column "${DB_PATH_LOCAL}" "$sql"
  else
    echo "Error: Could not find running container '${CONTAINER_NAME}' (podman/docker) or local DB at '${DB_PATH_LOCAL}'." >&2
    exit 1
  fi
}

echo "=================================================================="
echo " ROUTE ANALYSIS: ${ROUTE_NAME} ${SERVICE_DATE:+(Date: $SERVICE_DATE)}"
echo "=================================================================="
run_sql "
SELECT
    r.route_short_name AS route,
    a.agency_name AS operator,
    r.route_long_name AS description
FROM static_routes r
JOIN static_agencies a ON r.agency_id = a.agency_id
WHERE UPPER(r.route_short_name) = UPPER('${ROUTE_SAFE}');
"

echo ""
echo "=================================================================="
echo " 1. RELIABILITY BREAKDOWN"
echo "=================================================================="
run_sql "
SELECT
    t.classification,
    COUNT(*) AS trips,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 1) || '%' AS pct,
    ROUND(AVG(CASE WHEN t.vehicle_id IS NOT NULL OR r.route_type = 2 THEN t.end_delay_seconds END) / 60.0, 1) AS avg_end_delay_mins,
    ROUND(MAX(t.max_delay_seconds) / 60.0, 1) AS worst_peak_mins
FROM trips_finalized t
JOIN static_routes r ON t.route_id = r.route_id
WHERE UPPER(r.route_short_name) = UPPER('${ROUTE_SAFE}')
  ${DATE_FILTER}
GROUP BY t.classification
ORDER BY trips DESC;
"

echo ""
echo "=================================================================="
echo " 2. PERFORMANCE BY DIRECTION / DESTINATION"
echo "=================================================================="
run_sql "
SELECT
    COALESCE(t.trip_headsign, st.trip_headsign, '(unknown)') AS destination,
    COUNT(*) AS total,
    SUM(CASE WHEN t.classification = 'ON_TIME' THEN 1 ELSE 0 END) AS on_time,
    SUM(CASE WHEN t.classification = 'LATE' THEN 1 ELSE 0 END) AS late,
    SUM(CASE WHEN t.classification = 'CANCELED' THEN 1 ELSE 0 END) AS canceled,
    SUM(CASE WHEN t.classification = 'GHOST' THEN 1 ELSE 0 END) AS ghost,
    SUM(CASE WHEN t.classification = 'TERMINATED_EARLY' THEN 1 ELSE 0 END) AS short_turned,
    ROUND(AVG(CASE WHEN t.end_delay_seconds IS NOT NULL THEN t.end_delay_seconds END) / 60.0, 1) AS avg_delay_mins
FROM trips_finalized t
JOIN static_routes r ON t.route_id = r.route_id
LEFT JOIN static_trips st ON t.trip_id = st.trip_id
WHERE UPPER(r.route_short_name) = UPPER('${ROUTE_SAFE}')
  ${DATE_FILTER}
GROUP BY destination
ORDER BY total DESC;
"

echo ""
echo "=================================================================="
echo " 3. WORST HOURS OF THE DAY"
echo "=================================================================="
run_sql "
SELECT
    SUBSTR(
        COALESCE(
            t.gtfsr_start_time,
            printf('%02d:%02d:00', st.scheduled_start_seconds / 3600, (st.scheduled_start_seconds % 3600) / 60)
        ), 1, 2
    ) || ':00' AS hour_of_day,
    COUNT(*) AS trips,
    SUM(CASE WHEN t.classification = 'ON_TIME' THEN 1 ELSE 0 END) AS on_time,
    SUM(CASE WHEN t.classification = 'LATE' THEN 1 ELSE 0 END) AS late,
    SUM(CASE WHEN t.classification IN ('CANCELED', 'GHOST') THEN 1 ELSE 0 END) AS missed,
    ROUND(AVG(t.end_delay_seconds) / 60.0, 1) AS avg_end_delay_mins,
    ROUND(AVG(t.max_delay_seconds) / 60.0, 1) AS avg_peak_delay_mins
FROM trips_finalized t
JOIN static_routes r ON t.route_id = r.route_id
LEFT JOIN static_trips st ON t.trip_id = st.trip_id
WHERE UPPER(r.route_short_name) = UPPER('${ROUTE_SAFE}')
  ${DATE_FILTER}
GROUP BY hour_of_day
ORDER BY avg_end_delay_mins DESC, missed DESC;
"

echo ""
echo "=================================================================="
echo " 4. TOP 10 BOTTLENECK STOPS ON THIS ROUTE"
echo "=================================================================="
run_sql "
SELECT
    s.stop_code AS stop_num,
    s.stop_name,
    d.observed_arrivals AS arrivals,
    ROUND(d.cumulative_added_delay_seconds / 60.0, 1) AS total_added_mins,
    ROUND((d.cumulative_added_delay_seconds * 1.0 / NULLIF(d.observed_arrivals, 0)) / 60.0, 1) AS avg_added_mins,
    ROUND((d.cumulative_arrival_delay_seconds * 1.0 / NULLIF(d.observed_arrivals, 0)) / 60.0, 1) AS avg_arrival_delay_mins
FROM stop_daily_stats d
JOIN static_stops s ON d.stop_id = s.stop_id
JOIN static_routes r ON d.route_id = r.route_id
WHERE UPPER(r.route_short_name) = UPPER('${ROUTE_SAFE}')
  ${STOP_DATE_FILTER}
  AND d.observed_arrivals >= 2
ORDER BY d.cumulative_added_delay_seconds DESC
LIMIT 10;
"

echo ""
echo "=================================================================="
echo " 5. CANCELED & GHOST TRIPS ON THIS ROUTE (Last 15)"
echo "=================================================================="
run_sql "
SELECT
    t.service_date,
    COALESCE(
        t.gtfsr_start_time,
        printf('%02d:%02d:00', st.scheduled_start_seconds / 3600, (st.scheduled_start_seconds % 3600) / 60)
    ) AS sched_start,
    COALESCE(t.first_stop_name, fs.stop_name) AS origin_stop,
    COALESCE(t.trip_headsign, st.trip_headsign) AS destination,
    t.classification,
    t.finalized_at
FROM trips_finalized t
JOIN static_routes r ON t.route_id = r.route_id
LEFT JOIN static_trips st ON t.trip_id = st.trip_id
LEFT JOIN static_stops fs ON st.first_stop_id = fs.stop_id
WHERE UPPER(r.route_short_name) = UPPER('${ROUTE_SAFE}')
  AND t.classification IN ('CANCELED', 'GHOST')
  ${DATE_FILTER}
ORDER BY t.finalized_at DESC
LIMIT 15;
"

echo ""
echo "=================================================================="
echo " 6. LAST 15 FINALIZED TRIPS ON THIS ROUTE"
echo "=================================================================="
run_sql "
SELECT
    t.service_date,
    COALESCE(
        t.gtfsr_start_time,
        printf('%02d:%02d:00', st.scheduled_start_seconds / 3600, (st.scheduled_start_seconds % 3600) / 60)
    ) AS sched_start,
    COALESCE(t.trip_headsign, st.trip_headsign) AS destination,
    t.classification,
    t.vehicle_id,
    ROUND(t.end_delay_seconds / 60.0, 1) AS end_mins,
    ROUND(t.max_delay_seconds / 60.0, 1) AS peak_mins,
    t.operated_stop_count || '/' || t.scheduled_stop_count AS stops
FROM trips_finalized t
JOIN static_routes r ON t.route_id = r.route_id
LEFT JOIN static_trips st ON t.trip_id = st.trip_id
WHERE UPPER(r.route_short_name) = UPPER('${ROUTE_SAFE}')
  ${DATE_FILTER}
ORDER BY t.finalized_at DESC
LIMIT 15;
"
