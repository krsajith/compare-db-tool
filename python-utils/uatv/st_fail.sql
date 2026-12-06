SELECT CASE WHEN c.reltuples < 0 OR (s.last_analyze IS NULL AND s.last_autoanalyze IS NULL) THEN 'never_analyzed'
            WHEN s.n_dead_tup > 100000 AND s.n_dead_tup > 0.2 * greatest(s.n_live_tup, 1) THEN 'dead_tuples_over_20_percent'
            ELSE 'estimate_off_by_factor_3' END AS problem,
       c.relname AS table_name, s.n_live_tup AS live_rows, s.n_dead_tup AS dead_rows, c.reltuples::bigint AS planner_estimate,
       pg_size_pretty(pg_total_relation_size(c.oid)) AS total_size,
       coalesce(greatest(s.last_analyze, s.last_autoanalyze)::text, 'never') AS last_analyzed,
       CASE WHEN s.n_dead_tup > 100000 AND s.n_dead_tup > 0.2 * greatest(s.n_live_tup, 1)
            THEN 'VACUUM (ANALYZE) ' ELSE 'ANALYZE ' END || quote_ident(:schema) || '.' || quote_ident(c.relname) || ';' AS fix_sql
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
JOIN pg_stat_user_tables s ON s.relid = c.oid
WHERE n.nspname = :schema AND c.relkind IN ('r','p') AND NOT c.relispartition
  AND c.relname !~* '(^|_)(bkp|backup|bak|old|temp|tmp)(_|$|[0-9])|bkp|backup|_bak|typefix_[0-9]|mig_check|^parity_|^change_'
  AND s.n_live_tup > 10000
  AND ( c.reltuples < 0 OR (s.last_analyze IS NULL AND s.last_autoanalyze IS NULL)
        OR (s.n_dead_tup > 100000 AND s.n_dead_tup > 0.2 * greatest(s.n_live_tup, 1))
        OR (c.reltuples > 0 AND (s.n_live_tup > 3 * c.reltuples OR s.n_live_tup * 3 < c.reltuples)) )
ORDER BY pg_total_relation_size(c.oid) DESC
