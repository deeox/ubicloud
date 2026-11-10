SELECT
  ns.nspname AS schema_name,
  tbl.relname AS table_name,
  idx.relname AS index_name,
  COALESCE(stats.idx_scan, 0)::text AS scans,
  pg_relation_size(i.indexrelid)::text AS index_size_bytes,
  (COALESCE(table_stats.n_tup_ins, 0) + COALESCE(table_stats.n_tup_upd, 0) + COALESCE(table_stats.n_tup_del, 0))::text AS table_writes,
  -- Startup/recovery can leave the database reset time unset while shared statistics have a reset time.
  COALESCE(database_stats.stats_reset, (SELECT stats_reset FROM pg_stat_bgwriter))::text AS stats_reset_at,
  i.indisprimary AS is_primary,
  i.indisunique AS is_unique,
  EXISTS (SELECT 1 FROM pg_constraint constraint_row WHERE constraint_row.conindid = i.indexrelid) AS is_constraint_backed,
  i.indisreplident AS is_replica_identity,
  -- Expressions name user functions and types with their schema only because the unit's search_path is pg_catalog.
  pg_get_indexdef(i.indexrelid) AS index_definition
FROM pg_index i
JOIN pg_class idx ON idx.oid = i.indexrelid
JOIN pg_class tbl ON tbl.oid = i.indrelid
JOIN pg_namespace ns ON ns.oid = tbl.relnamespace
LEFT JOIN pg_stat_user_indexes stats ON stats.indexrelid = i.indexrelid
LEFT JOIN pg_stat_user_tables table_stats ON table_stats.relid = tbl.oid
LEFT JOIN pg_stat_database database_stats ON database_stats.datname = current_database()
WHERE ns.nspname NOT IN ('pg_catalog', 'information_schema')
  AND ns.nspname !~ '^pg_'
  AND tbl.relkind IN ('r', 'm')
  AND idx.relkind = 'i'
  AND i.indisvalid
  AND NOT EXISTS (SELECT 1 FROM pg_inherits WHERE inhrelid = i.indexrelid)
  AND (SELECT NOT pg_is_in_recovery())
ORDER BY pg_relation_size(i.indexrelid) DESC, i.indexrelid
-- One row past PgSample::INDEX_LIMIT shows the list was cut.
LIMIT 401
