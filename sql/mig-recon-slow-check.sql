-- =====================================================================================
-- mig-recon-slow-check.sql   READ ONLY (catalog and statistics views only). Why is the recon build slow after a migration?
-- Source: knowledge-base/postgres-optimisation-playbook.md (sections 1.3, 4.3, 7) and TECH-LEARNINGS.md (points 5, 6, 9, 13, 22).
-- Run in DBeaver on the database you mean (dev): Alt+X runs the whole file, one result tab per check. Changes nothing.
-- Send back the result tabs C1 to C7.
-- =====================================================================================
SET search_path TO opera, public;
SET statement_timeout = '120s';

-- C1 which database / server and the session settings the recon functions start from
SELECT 'C1 where' AS check_name, current_database() AS db, inet_server_addr()::text AS server, version() AS pg_version,
       current_setting('work_mem') AS work_mem, current_setting('maintenance_work_mem') AS maintenance_work_mem,
       current_setting('max_parallel_workers_per_gather') AS parallel_per_gather, current_setting('jit') AS jit,
       current_setting('random_page_cost') AS random_page_cost, current_setting('effective_cache_size') AS effective_cache_size,
       current_setting('shared_buffers') AS shared_buffers;

-- C2 the deployed recon functions: settings stored on the function, and whether the slow per-column pattern is still inside
-- (expect work_mem=256MB, search_path=opera, public, and for the staged versions plan_cache_mode / jit / enable_nestloop;
--  search_path = opera_migration would mean the cutover re-point (61_fix_schema_refs) did not reach this function)
SELECT 'C2 functions' AS check_name, p.proname, pg_get_function_identity_arguments(p.oid) AS args,
       p.proconfig AS function_settings,
       (p.prosrc ~ 'jsonb_populate_record') AS has_jsonb_populate_record,
       (p.prosrc ~ 'CREATE TEMP TABLE') AS is_staged,
       length(p.prosrc) AS src_bytes, md5(p.prosrc) AS src_md5
FROM pg_proc p
WHERE p.pronamespace = 'opera'::regnamespace
  AND (p.proname LIKE 'recon\_materialize\_%' OR p.proname LIKE 'recon\_postprocess\_%'
       OR p.proname = 'fn_latest_active_lot_reconcile' OR p.proname = 'recon_resolve_date_context')
ORDER BY p.proname;

-- C3 statistics and vacuum state of the tables the builders read and write (bulk loads leave tables un-analyzed and un-vacuumed;
-- relallvisible near relpages = index-only scans work, near 0 = every index-only scan goes to the heap)
SELECT 'C3 stats' AS check_name, s.relname, s.n_live_tup, s.n_dead_tup,
       s.last_analyze::text AS last_analyze, s.last_autoanalyze::text AS last_autoanalyze,
       s.last_vacuum::text AS last_vacuum, s.last_autovacuum::text AS last_autovacuum,
       c.relpages, c.relallvisible,
       CASE WHEN c.relpages > 0 THEN round(100.0 * c.relallvisible / c.relpages, 0) END AS pct_all_visible,
       pg_size_pretty(pg_total_relation_size(c.oid)) AS total_size
FROM pg_stat_user_tables s JOIN pg_class c ON c.oid = s.relid
WHERE s.schemaname = 'opera'
  AND (s.relname IN ('deal_active_lots_table','latest_active_lot','deal_ticket_table','cloned_deal_ticket_table',
                     'settlement_price_table','underlying_settle_value_table','underlying_actual_value_table',
                     'security_settlement_value_table','security_last_actual_value_table','security_traders_value_table',
                     'valuation_date_table','currency_spot_mapping_table','product_master_table','correl_product_mapping')
       OR s.relname LIKE 'recon\_%')
ORDER BY c.relpages DESC;

-- C4 indexes that are not valid or not ready (a failed index build during "finish indexes" leaves one behind: never used)
SELECT 'C4 invalid indexes' AS check_name, c.relname AS index_name, t.relname AS table_name, i.indisvalid, i.indisready
FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_class t ON t.oid = i.indrelid
WHERE t.relnamespace = 'opera'::regnamespace AND (NOT i.indisvalid OR NOT i.indisready);

-- C5 index count and whether a tenant_id-leading index exists, for the big input tables (tenant_id must lead: playbook / TECH-LEARNINGS 6)
SELECT 'C5 indexes' AS check_name, t.relname AS table_name, count(*) AS indexes,
       count(*) FILTER (WHERE pg_get_indexdef(i.indexrelid) ~ '\(tenant_id') AS tenant_leading,
       string_agg(c.relname, ', ' ORDER BY c.relname) FILTER (WHERE pg_get_indexdef(i.indexrelid) ~ '\(tenant_id, business_unit') AS tenant_bu_indexes
FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid JOIN pg_class t ON t.oid = i.indrelid
WHERE t.relnamespace = 'opera'::regnamespace
  AND t.relname IN ('deal_active_lots_table','latest_active_lot','deal_ticket_table','cloned_deal_ticket_table',
                    'settlement_price_table','underlying_settle_value_table','security_settlement_value_table',
                    'security_last_actual_value_table','security_traders_value_table','recon_settle_snapshot',
                    'recon_actual_snapshot','recon_traders_snapshot')
GROUP BY t.relname ORDER BY t.relname;

-- C6 triggers that are not enabled (tgenabled O = enabled) and constraints still NOT VALID
SELECT 'C6 triggers' AS check_name, c.relname AS table_name, t.tgname, t.tgenabled
FROM pg_trigger t JOIN pg_class c ON c.oid = t.tgrelid
WHERE c.relnamespace = 'opera'::regnamespace AND NOT t.tgisinternal AND t.tgenabled <> 'O'
ORDER BY 2, 3;

-- C7 what is running or waiting right now (a recon build waiting on a Lock or on advisory = another session holds it:
-- TECH-LEARNINGS 22; autovacuum running on a big table also shows here)
SELECT 'C7 active' AS check_name, a.pid, a.usename, a.application_name, a.state, a.wait_event_type, a.wait_event,
       to_char(now() - a.xact_start, 'HH24:MI:SS') AS xact_age, to_char(now() - a.query_start, 'HH24:MI:SS') AS query_age,
       pg_blocking_pids(a.pid)::text AS blocked_by, left(translate(a.query, chr(10) || chr(13) || chr(9), '   '), 140) AS query_start_text
FROM pg_stat_activity a
WHERE a.datname = current_database() AND a.pid <> pg_backend_pid() AND a.state <> 'idle'
ORDER BY a.xact_start NULLS LAST;
