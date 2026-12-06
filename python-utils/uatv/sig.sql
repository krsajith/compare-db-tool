-- signatures of the structure objects of schema :schema (same text runs on the reference and on UAT)
WITH t AS (
  SELECT c.oid, c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = :schema AND c.relkind IN ('r','p') AND NOT c.relispartition
    AND c.relname !~* '(^|_)(bkp|backup|bak|old|temp|tmp)(_|$|[0-9])|bkp|backup|_bak|typefix_[0-9]|mig_check|^parity_|^change_|^recon_(actual|settle|traders)_snapshot$|^databasechangelog'
)
SELECT 'index' AS kind, t.relname AS table_name, ic.relname AS name,
       t.relname || '|' || i.indisunique::text || '|' || am.amname || '|' || i.indoption::text || '|' ||
       (SELECT string_agg(pg_get_indexdef(i.indexrelid, k, true), ',' ORDER BY k) FROM generate_series(1, i.indnatts) k) || '|' ||
       coalesce(replace(pg_get_expr(i.indpred, i.indrelid), :schema || '.', ''), '') AS sig,
       regexp_replace(replace(replace(pg_get_indexdef(i.indexrelid), :schema || '.', ''), 'INDEX ', 'INDEX CONCURRENTLY IF NOT EXISTS '), ' ON ', ' ON ' || :schema || '.') || ';' AS def
FROM pg_index i JOIN pg_class ic ON ic.oid = i.indexrelid JOIN pg_am am ON am.oid = ic.relam JOIN t ON t.oid = i.indrelid
WHERE i.indisvalid AND NOT EXISTS (SELECT 1 FROM pg_constraint k WHERE k.conindid = i.indexrelid AND k.contype IN ('p','u','x'))
UNION ALL
SELECT 'constraint', t.relname, k.conname, t.relname || '|' || k.contype::text || '|' || replace(pg_get_constraintdef(k.oid), :schema || '.', ''),
       CASE WHEN k.contype IN ('p','u') THEN '-- duplicates would block this: SELECT count(*) FROM (SELECT 1 FROM ' || quote_ident(:schema) || '.' || quote_ident(t.relname) || ' GROUP BY ' ||
            rtrim(substr(pg_get_constraintdef(k.oid), strpos(pg_get_constraintdef(k.oid), '(') + 1), ')') || ' HAVING count(*) > 1) d;' || chr(10) ELSE '' END ||
       'ALTER TABLE ' || quote_ident(:schema) || '.' || quote_ident(t.relname) || ' ADD CONSTRAINT ' || quote_ident(k.conname) || ' ' ||
       replace(replace(pg_get_constraintdef(k.oid), :schema || '.', ''), 'REFERENCES ', 'REFERENCES ' || :schema || '.') || ';'
FROM pg_constraint k JOIN t ON t.oid = k.conrelid WHERE k.contype IN ('p','u','f','c') AND k.convalidated
UNION ALL
SELECT 'column', t.relname, a.attname, t.relname || '|' || a.attname || '|' || format_type(a.atttypid, a.atttypmod) || '|' || a.attnotnull::text,
       'ALTER TABLE ' || quote_ident(:schema) || '.' || quote_ident(t.relname) || ' ADD COLUMN IF NOT EXISTS ' || quote_ident(a.attname) || ' ' || format_type(a.atttypid, a.atttypmod) || CASE WHEN a.attnotnull THEN ' NOT NULL' ELSE '' END
FROM pg_attribute a JOIN t ON t.oid = a.attrelid WHERE a.attnum > 0 AND NOT a.attisdropped
UNION ALL
SELECT 'trigger', t.relname, tg.tgname, t.relname || '|' || tg.tgname || '|' || (tg.tgenabled <> 'D')::text,
       pg_get_triggerdef(tg.oid) || ';'
FROM pg_trigger tg JOIN t ON t.oid = tg.tgrelid WHERE NOT tg.tgisinternal
