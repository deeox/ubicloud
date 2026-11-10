SELECT name, current_setting(name) AS value
FROM pg_settings
WHERE name = ANY (ARRAY[
    'autovacuum',
    'autovacuum_max_workers',
    'autovacuum_naptime',
    'autovacuum_vacuum_cost_limit',
    'autovacuum_vacuum_cost_delay',
    'vacuum_cost_limit',
    'autovacuum_work_mem',
    'maintenance_work_mem',
    'shared_buffers',
    'autovacuum_vacuum_scale_factor',
    'autovacuum_vacuum_threshold',
    'autovacuum_vacuum_insert_scale_factor',
    'autovacuum_vacuum_insert_threshold'
  ])
  AND (SELECT NOT pg_is_in_recovery())
