SELECT
  ns.nspname AS schema_name,
  tbl.relname AS table_name,
  COALESCE(stats.n_live_tup, 0)::text AS live_tuples,
  COALESCE(stats.n_dead_tup, 0)::text AS dead_tuples,
  LEAST(settings.vacuum_base + settings.vacuum_scale * GREATEST(tbl.reltuples, 0), NULLIF(settings.vacuum_max, -1))::text AS vacuum_threshold,
  settings.vacuum_base::text AS vacuum_base_threshold,
  GREATEST(tbl.reltuples, 0)::text AS vacuum_tuple_count,
  NULLIF(settings.vacuum_max, -1)::text AS vacuum_max_threshold,
  settings.vacuum_scale::text AS current_scale_factor,
  COALESCE(stats.n_ins_since_vacuum, 0)::text AS inserts_since_vacuum,
  (settings.insert_base + settings.insert_scale * settings.insert_tuples)::text AS insert_vacuum_threshold,
  settings.insert_base::text AS insert_base_threshold,
  settings.insert_tuples::text AS insert_tuple_count,
  settings.insert_scale::text AS current_insert_scale_factor,
  (current_setting('autovacuum')::boolean AND COALESCE(
    (SELECT option_value::boolean FROM pg_options_to_table(tbl.reloptions) WHERE option_name = 'autovacuum_enabled'), true
  )) AS autovacuum_enabled,
  (settings.insert_base >= 0) AS insert_vacuum_enabled,
  stats.last_autovacuum::text AS last_autovacuum_at,
  COALESCE(stats.autovacuum_count, 0)::text AS autovacuum_count,
  age(tbl.relfrozenxid)::text AS transaction_id_age
FROM pg_stat_user_tables stats
JOIN pg_class tbl ON tbl.oid = stats.relid
JOIN pg_namespace ns ON ns.oid = tbl.relnamespace
CROSS JOIN LATERAL (
  SELECT
    GREATEST(tbl.reltuples, 0) * CASE
      WHEN current_setting('server_version_num')::integer >= 180000 AND tbl.relpages > 0
        THEN 1 - LEAST(COALESCE((to_jsonb(tbl)->>'relallfrozen')::double precision, 0), tbl.relpages) / tbl.relpages
      ELSE 1
    END AS insert_tuples,
    COALESCE((SELECT option_value::double precision FROM pg_options_to_table(tbl.reloptions) WHERE option_name = 'autovacuum_vacuum_threshold'), current_setting('autovacuum_vacuum_threshold')::double precision) AS vacuum_base,
    COALESCE((SELECT option_value::double precision FROM pg_options_to_table(tbl.reloptions) WHERE option_name = 'autovacuum_vacuum_scale_factor'), current_setting('autovacuum_vacuum_scale_factor')::double precision) AS vacuum_scale,
    COALESCE((SELECT option_value::double precision FROM pg_options_to_table(tbl.reloptions) WHERE option_name = 'autovacuum_vacuum_max_threshold'), current_setting('autovacuum_vacuum_max_threshold', true)::double precision, -1) AS vacuum_max,
    COALESCE((SELECT option_value::double precision FROM pg_options_to_table(tbl.reloptions) WHERE option_name = 'autovacuum_vacuum_insert_threshold'), current_setting('autovacuum_vacuum_insert_threshold')::double precision) AS insert_base,
    COALESCE((SELECT option_value::double precision FROM pg_options_to_table(tbl.reloptions) WHERE option_name = 'autovacuum_vacuum_insert_scale_factor'), current_setting('autovacuum_vacuum_insert_scale_factor')::double precision) AS insert_scale
) settings
WHERE ns.nspname NOT IN ('pg_catalog', 'information_schema')
  AND ns.nspname !~ '^pg_'
  AND tbl.relkind IN ('r', 'm')
  AND (SELECT NOT pg_is_in_recovery())
ORDER BY GREATEST(
  COALESCE(stats.n_dead_tup, 0) - LEAST(settings.vacuum_base + settings.vacuum_scale * GREATEST(tbl.reltuples, 0), NULLIF(settings.vacuum_max, -1)),
  CASE WHEN settings.insert_base >= 0
    THEN COALESCE(stats.n_ins_since_vacuum, 0) - (settings.insert_base + settings.insert_scale * settings.insert_tuples)
    ELSE 0
  END,
  0
) DESC, tbl.oid
-- One row past PgSample::TABLE_LIMIT shows the list was cut.
LIMIT 201
