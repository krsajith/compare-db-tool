SELECT 'setting' AS kind, name AS item, setting || coalesce(unit, '') AS value, '' AS extra FROM pg_settings
WHERE name IN ('server_version','shared_buffers','effective_cache_size','work_mem','maintenance_work_mem','random_page_cost','max_parallel_workers_per_gather','autovacuum','autovacuum_vacuum_scale_factor','autovacuum_analyze_scale_factor','default_statistics_target','jit')
UNION ALL
SELECT 'role_search_path', coalesce(r.rolname, '(database default)'), array_to_string(d.setconfig, ' | '), ''
FROM pg_db_role_setting d LEFT JOIN pg_roles r ON r.oid = d.setrole WHERE d.setdatabase IN (0, (SELECT oid FROM pg_database WHERE datname = current_database()))
UNION ALL
SELECT * FROM (SELECT 'top_table_size', c.relname, pg_size_pretty(pg_total_relation_size(c.oid)),
       'rows~' || c.reltuples::bigint || ' indexes=' || pg_size_pretty(pg_indexes_size(c.oid))
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = :schema AND c.relkind IN ('r','p') AND NOT c.relispartition
ORDER BY pg_total_relation_size(c.oid) DESC LIMIT 30) z
