WITH t AS (
  SELECT c.oid, c.relname, c.reltuples::bigint AS est
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = :schema AND c.relkind IN ('r','p') AND NOT c.relispartition
    AND c.relname !~* '(^|_)(bkp|backup|bak|old|temp|tmp)(_|$|[0-9])|bkp|backup|_bak|typefix_[0-9]|mig_check|^parity_|^change_'
)
SELECT 'invalid_index' AS problem, t.relname AS table_name, ic.relname AS object,
       'DROP INDEX CONCURRENTLY IF EXISTS ' || quote_ident(:schema) || '.' || quote_ident(ic.relname) || '; -- then recreate from: ' || pg_get_indexdef(i.indexrelid) AS fix_sql
FROM pg_index i JOIN pg_class ic ON ic.oid = i.indexrelid JOIN t ON t.oid = i.indrelid
WHERE NOT i.indisvalid OR NOT i.indisready
UNION ALL
SELECT 'no_primary_key_or_unique', t.relname, t.relname,
       '-- check duplicates first: SELECT count(*) - count(DISTINCT <key cols>) FROM ' || quote_ident(:schema) || '.' || quote_ident(t.relname) || '; then ALTER TABLE ... ADD PRIMARY KEY (...) per the Liquibase changeset'
FROM t WHERE NOT EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = t.oid AND (i.indisprimary OR i.indisunique) AND i.indisvalid)
UNION ALL
SELECT 'duplicate_index', t.relname, ic.relname || ' = ' || ic2.relname,
       'DROP INDEX CONCURRENTLY IF EXISTS ' || quote_ident(:schema) || '.' || quote_ident(ic2.relname) || ';'
FROM pg_index i
JOIN pg_index i2 ON i2.indrelid = i.indrelid AND i2.indexrelid > i.indexrelid
  AND i2.indkey::text = i.indkey::text AND i2.indclass::text = i.indclass::text AND i2.indoption::text = i.indoption::text
  AND coalesce(pg_get_expr(i2.indpred, i2.indrelid),'') = coalesce(pg_get_expr(i.indpred, i.indrelid),'')
  AND coalesce(pg_get_expr(i2.indexprs, i2.indrelid),'') = coalesce(pg_get_expr(i.indexprs, i.indrelid),'')
  AND i2.indisunique = i.indisunique
JOIN pg_class ic ON ic.oid = i.indexrelid JOIN pg_class ic2 ON ic2.oid = i2.indexrelid JOIN t ON t.oid = i.indrelid
WHERE NOT EXISTS (SELECT 1 FROM pg_constraint k WHERE k.conindid = i2.indexrelid)
ORDER BY 1, 2, 3
