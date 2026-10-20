-- A leader's pg_blocking_pids() covers its workers. All waits are kept so blockers show as waiting.
WITH waiter AS (
  SELECT DISTINCT ON (session_pid)
         coalesce(CASE WHEN w.backend_type = 'parallel worker' THEN w.leader_pid END, w.pid) AS session_pid,
         w.wait_event AS lock_type,
         lw.mode,
         lw.waitstart
  FROM pg_stat_activity w
  LEFT JOIN pg_locks lw ON lw.pid = w.pid AND NOT lw.granted
  WHERE w.wait_event_type = 'Lock'
  ORDER BY session_pid, lw.waitstart
),
pair AS (
  SELECT waiter.*, b.pid AS blocking_pid
  FROM waiter
  CROSS JOIN LATERAL (SELECT DISTINCT unnest(pg_blocking_pids(waiter.session_pid)) AS pid) b
),
-- Lock-queue pairs grow quadratically; take every session's first blocker before any second.
capped AS (
  SELECT pair.*,
         count(*) OVER () AS total_pairs,
         row_number() OVER (PARTITION BY pair.session_pid ORDER BY pair.blocking_pid) AS n
  FROM pair
  WHERE pair.session_pid IN (SELECT pid FROM pg_stat_activity
                             WHERE backend_type = 'client backend'
                               AND coalesce(usename, '') NOT IN ('ubi_monitoring', 'ubi_replication')
                               AND datname IS DISTINCT FROM 'ubi_admin')
  ORDER BY n, waitstart NULLS LAST
  LIMIT 500
)
-- Query ids only; Query Insights supplies the text.
SELECT now() AS sampled_at,
       blocked.pid AS blocked_pid,
       blocked.backend_start AS blocked_backend_start,
       blocked.usename AS blocked_user,
       blocked.datname AS database,
       blocked.application_name AS blocked_app,
       capped.lock_type,
       capped.mode AS blocked_mode,
       capped.waitstart AS wait_started_at,
       extract(epoch FROM clock.now - capped.waitstart) AS blocked_seconds,
       blocked.query_id AS blocked_query_id,
       capped.blocking_pid,
       blocking.backend_start AS blocking_backend_start,
       blocking.datname AS blocking_database,
       blocking.usename AS blocking_user,
       blocking.application_name AS blocking_app,
       CASE WHEN capped.blocking_pid = 0 THEN 'prepared transaction' ELSE blocking.backend_type END AS blocking_backend_type,
       blocking.state AS blocking_state,
       extract(epoch FROM clock.now - blocking.xact_start) AS blocking_xact_seconds,
       capped.blocking_pid IN (SELECT session_pid FROM pair) AS blocking_is_waiting,
       coalesce(blocking.usename IN ('ubi_monitoring', 'ubi_replication')
                OR blocking.datname = 'ubi_admin', false) AS blocking_internal,
       blocking.query_id AS blocking_query_id,
       capped.total_pairs
FROM capped
JOIN pg_stat_activity blocked ON blocked.pid = capped.session_pid
LEFT JOIN pg_stat_activity blocking ON blocking.pid = capped.blocking_pid
-- The scalar subquery reads the clock once, after the waits.
CROSS JOIN (SELECT (SELECT clock_timestamp()) AS now) clock
ORDER BY blocked_seconds DESC NULLS LAST
