WITH t AS (
  SELECT c.oid, c.relname, c.reltuples::bigint AS est
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = :schema AND c.relkind IN ('r','p') AND NOT c.relispartition
    AND c.relname !~* '(^|_)(bkp|backup|bak|old|temp|tmp)(_|$|[0-9])|bkp|backup|_bak|typefix_[0-9]|mig_check|^parity_|^change_'
)
SELECT 'tenant_id_not_leading_in_any_index' AS problem, t.relname AS table_name, t.est AS est_rows,
       '-- add (tenant_id, <filter cols>) index only if queries filter by tenant_id first; see Liquibase reference' AS note
FROM t WHERE t.est > 100000
  AND EXISTS (SELECT 1 FROM pg_attribute a WHERE a.attrelid = t.oid AND a.attname = 'tenant_id' AND NOT a.attisdropped)
  AND NOT EXISTS (SELECT 1 FROM pg_index i JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = i.indkey[0]
                  WHERE i.indrelid = t.oid AND a.attname = 'tenant_id' AND i.indisvalid)
UNION ALL
SELECT 'updated_timestamp_not_indexed', t.relname, t.est,
       'CREATE INDEX CONCURRENTLY IF NOT EXISTS ix_' || t.relname || '_tenant_updated ON ' || quote_ident(:schema) || '.' || quote_ident(t.relname) || ' (tenant_id, updated_timestamp DESC);'
FROM t WHERE t.est > 100000
  AND EXISTS (SELECT 1 FROM pg_attribute a WHERE a.attrelid = t.oid AND a.attname = 'updated_timestamp' AND NOT a.attisdropped)
  AND EXISTS (SELECT 1 FROM pg_attribute a WHERE a.attrelid = t.oid AND a.attname = 'tenant_id' AND NOT a.attisdropped)
  AND NOT EXISTS (SELECT 1 FROM pg_index i JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY(i.indkey)
                  WHERE i.indrelid = t.oid AND a.attname = 'updated_timestamp' AND i.indisvalid)
UNION ALL
SELECT 'fk_without_leading_index', t.relname, t.est,
       'CREATE INDEX CONCURRENTLY IF NOT EXISTS ix_' || t.relname || '_' || k.conname || ' ON ' || quote_ident(:schema) || '.' || quote_ident(t.relname) || ' (' ||
       (SELECT string_agg(quote_ident(a.attname), ',' ORDER BY x.ord) FROM unnest(k.conkey) WITH ORDINALITY x(attnum, ord) JOIN pg_attribute a ON a.attrelid = k.conrelid AND a.attnum = x.attnum) || ');'
FROM pg_constraint k JOIN t ON t.oid = k.conrelid
WHERE k.contype = 'f' AND t.est > 100000
  AND NOT EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = k.conrelid AND i.indisvalid
                  AND (i.indkey::int2[])[0 : array_length(k.conkey, 1) - 1] = k.conkey)
ORDER BY 1, 3 DESC, 2
