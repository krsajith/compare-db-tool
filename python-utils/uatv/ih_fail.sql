WITH ref(name) AS (VALUES
@@REFNAMES@@
), t AS (
  SELECT c.oid, c.relname, c.reltuples::bigint AS est,
         c.relname ~ '[ ]' OR c.relname ~* 'backout|^usv_(missing|src_keys)$|^restore_error_log$|^existing_views$' AS scratch
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = :schema AND c.relkind IN ('r','p') AND NOT c.relispartition
    AND c.relname !~* '(^|_)(bkp|backup|bak|old|temp|tmp)(_|$|[0-9])|bkp|backup|_bak|typefix_[0-9]|mig_check|^parity_|^change_'
), ix AS (
  SELECT i.indexrelid, i.indrelid, ic.relname AS iname, (r.name IS NOT NULL) AS in_ref,
         EXISTS (SELECT 1 FROM pg_constraint k WHERE k.conindid = i.indexrelid) AS is_con,
         pg_relation_size(i.indexrelid) AS sz,
         i.indkey::text || '/' || i.indclass::text || '/' || i.indoption::text || '/' || i.indisunique::text || '/' ||
         coalesce(pg_get_expr(i.indpred, i.indrelid), '') || '/' || coalesce(pg_get_expr(i.indexprs, i.indrelid), '') AS sig
  FROM pg_index i JOIN pg_class ic ON ic.oid = i.indexrelid LEFT JOIN ref r ON r.name = ic.relname
  WHERE i.indisvalid AND i.indrelid IN (SELECT oid FROM t)
)
SELECT 'invalid_index' AS problem, t.relname AS table_name, ic.relname AS object, pg_size_pretty(pg_relation_size(i.indexrelid)) AS size,
       'DROP INDEX CONCURRENTLY IF EXISTS ' || quote_ident(:schema) || '.' || quote_ident(ic.relname) || '; -- then recreate from: ' || pg_get_indexdef(i.indexrelid) AS fix_sql
FROM pg_index i JOIN pg_class ic ON ic.oid = i.indexrelid JOIN t ON t.oid = i.indrelid
WHERE NOT i.indisvalid OR NOT i.indisready
UNION ALL
SELECT 'scratch_table', t.relname, t.relname, pg_size_pretty(pg_total_relation_size(t.oid)),
       '-- review, then: DROP TABLE ' || quote_ident(:schema) || '.' || quote_ident(t.relname) || ';  (leftover working table, not part of the Liquibase schema)'
FROM t WHERE t.scratch
UNION ALL
SELECT 'no_primary_key_or_unique', t.relname, t.relname, pg_size_pretty(pg_total_relation_size(t.oid)),
       '-- check duplicates first: SELECT count(*) - count(DISTINCT <key cols>) FROM ' || quote_ident(:schema) || '.' || quote_ident(t.relname) || '; then ALTER TABLE ... ADD PRIMARY KEY (...) per the Liquibase changeset (uatv-01 lists the constraint if Liquibase defines one)'
FROM t WHERE NOT t.scratch AND NOT EXISTS (SELECT 1 FROM pg_index i WHERE i.indrelid = t.oid AND (i.indisprimary OR i.indisunique) AND i.indisvalid)
UNION ALL
SELECT 'duplicate_index', t.relname, x.iname::text || '  (same as ' || (SELECT string_agg(y.iname::text, ', ') FROM ix y WHERE y.indrelid = x.indrelid AND y.sig = x.sig AND y.indexrelid <> x.indexrelid) || ')',
       pg_size_pretty(x.sz),
       'DROP INDEX CONCURRENTLY IF EXISTS ' || quote_ident(:schema) || '.' || quote_ident(x.iname) || ';'
FROM ix x JOIN t ON t.oid = x.indrelid
WHERE NOT x.is_con AND NOT x.in_ref AND EXISTS (
  SELECT 1 FROM ix y WHERE y.indrelid = x.indrelid AND y.sig = x.sig AND y.indexrelid <> x.indexrelid
    AND (y.is_con OR y.in_ref OR y.indexrelid < x.indexrelid))
UNION ALL
SELECT 'duplicate_in_liquibase_itself', t.relname, x.iname::text || ' = ' || y.iname::text, pg_size_pretty(x.sz),
       '-- review: both indexes are defined by Liquibase; dropping one needs a Liquibase change first'
FROM ix x JOIN ix y ON y.indrelid = x.indrelid AND y.sig = x.sig AND y.indexrelid > x.indexrelid JOIN t ON t.oid = x.indrelid
WHERE x.in_ref AND y.in_ref
ORDER BY 1, 2, 3
