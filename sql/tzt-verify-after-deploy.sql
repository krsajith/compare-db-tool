-- OGP TZT multiplier: check after deploying PR 409 (recon) and PR 410 (netting P&L, deal ticket).
-- READ ONLY. Run the whole file in DBeaver (Alt+X) and read the Output tab (Ctrl+Shift+O), or: psql -f this file.
-- Run it once BEFORE the deploy and once after the deploy + OGP recon refresh (settle, traders).
-- PASS = every row right.  FAIL = wrong rows.  NOT TESTED = no TZT rows, proves nothing.  ERROR = the check could not run.
-- Recon checks use the latest published date of each snapshot; "published" must be later than the deploy.
DO $verify$
DECLARE
    c_tenant CONSTANT text := '227cd5f5-4498-4dba-bda9-05b8edc41113';
    -- month hours for the id in column %s
    c_hours  CONSTANT text := '(SELECT em.mult_factor + CASE WHEN em.month_label = ''G'' AND right(rtrim(%1$s), 2) IN (''28'',''32'',''36'',''40'') THEN 24 ELSE 0 END'
                           || ' FROM opera.extract_mult_factor_table em WHERE em.month_label = upper(left(reverse(split_part(reverse(rtrim(%1$s)), '' '', 1)), 1)))';
    c_recon  CONSTANT text := 'SELECT count(*) FILTER (WHERE %3$s), count(*) FILTER (WHERE %3$s AND (h.mult_factor::float8 IS DISTINCT FROM %4$s OR h.lot_mult1::float8 IS DISTINCT FROM %5$s)),'
                           || ' ''date '' || max(h.settlement_date) || '', published '' || max(h.published_at)'
                           || ' FROM opera.%1$s h JOIN opera.cloned_security_info_table s ON s.tenant_id = h.tenant_id AND s.business_unit = h.business_unit AND s.security_id = h.security_id'
                           || ' JOIN opera.product_master_table pm ON pm.tenant_id = s.tenant_id AND pm.invenio_product_code = s.product_code'
                           || ' WHERE h.tenant_id = %2$L AND h.business_unit = ''OGP'' AND h.settlement_date = (SELECT max(settlement_date) FROM opera.%1$s WHERE tenant_id = %2$L AND business_unit = ''OGP'')';
    v_checks text[][] := ARRAY[]::text[][];
    v_i int; v_rows bigint; v_wrong bigint; v_detail text; v_def text; v_name text; r record;
BEGIN
    PERFORM set_config('transaction_read_only', 'on', true);
    PERFORM set_config('statement_timeout', '10min', true);

    RAISE NOTICE '--- 1. Is the new code installed? ---';
    FOR r IN SELECT * FROM (VALUES
                ('409', 'recon_materialize_settle', 'f'), ('409', 'recon_materialize_traders', 'f'), ('409', 'recon_materialize_actual', 'f'),
                ('410', 'fn_netting_pnl_report', 'f'), ('410', 'helper_netting_pnl_view', 'v'), ('410', 'deal_ticket_security_info_table_view', 'v')) x(pr, obj, kind)
    LOOP
        IF r.kind = 'f' THEN
            SELECT string_agg(p.prosrc, ' ') INTO v_def FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE n.nspname = 'opera' AND p.proname = r.obj;
        ELSE
            SELECT pg_get_viewdef(to_regclass('opera.' || r.obj)) INTO v_def;
        END IF;
        RAISE NOTICE 'PR % | % | %', r.pr, rpad(r.obj, 38), CASE WHEN v_def IS NULL THEN 'MISSING'
             WHEN v_def NOT LIKE '%extract_mult_factor_table%' THEN 'OLD (fixed 744)'
             WHEN v_def LIKE '%em.month_label IS NOT NULL%' OR v_def ~* 'coalesce\(tzt\.mult_factor' THEN 'FIRST COMMIT, not the reviewed one'
             ELSE 'NEW' END;
    END LOOP;

    -- name, query returning: rows, wrong rows, detail
    FOREACH v_name IN ARRAY ARRAY['settle', 'traders', 'actual'] LOOP
        v_def := CASE v_name WHEN 'settle' THEN 'helper_settle_p_and_g_view_cache_table' WHEN 'traders' THEN 'helper_traders_p_and_g_view_cache_table'
                             ELSE 'helper_actual_settle_p_and_g_view_cache_table' END;
        v_checks := v_checks || ARRAY[ARRAY['409 | recon ' || v_name || ': TZT = month hours',
                        format(c_recon, v_def, c_tenant, 'pm.bbg_product_code = ''TZT''', format(c_hours, 's.underlying1_id'), format(c_hours, 's.underlying1_id'))],
                    ARRAY['409 | recon ' || v_name || ': other products unchanged',
                        format(c_recon, v_def, c_tenant, 'pm.bbg_product_code IS DISTINCT FROM ''TZT''', 'pm.murex_mult::float8', 'pm.lot_mult::float8')]];
    END LOOP;
    v_checks := v_checks || ARRAY[
        ARRAY['410 | netting P&L: TZT = month hours', format(
            'SELECT count(*), count(*) FILTER (WHERE n.mult_factor::float8 IS DISTINCT FROM %s), ''netting dates '' || min(n.netting_date) || '' to '' || max(n.netting_date)'
            || ' FROM opera.helper_netting_pnl_view n JOIN (SELECT DISTINCT trade_id, security_id FROM opera.cloned_deal_ticket_table WHERE tenant_id = %2$L AND business_unit = ''OGP'' AND is_latest_version = 1) t ON t.trade_id = n.trade_id'
            || ' JOIN opera.security_info_table si ON si.tenant_id = n.tenant_id AND si.business_unit = n.business_unit AND si.security_id = t.security_id'
            || ' WHERE n.tenant_id = %2$L AND n.business_unit = ''OGP'' AND n.product_code = ''TZT''', format(c_hours, 'si.underlying1_id'), c_tenant)],
        ARRAY['410 | deal ticket: TZT = month hours', format(
            'SELECT count(*), count(*) FILTER (WHERE d.mult_factor::float8 IS DISTINCT FROM %s), '''' FROM opera.deal_ticket_security_info_table_view d'
            || ' WHERE d.tenant_id = %L AND d.business_unit = ''OGP'' AND d.product_code = ''TZT''', format(c_hours, 'd.p1_name'), c_tenant)],
        ARRAY['--- | client statement: still product master', format(
            'SELECT count(*), count(*) FILTER (WHERE c.mult_factor::float8 IS DISTINCT FROM (SELECT max(murex_mult)::float8 FROM opera.product_master_table WHERE tenant_id = %1$L AND bbg_product_code = ''TZT'')), ''date '' || max(c.value_date)'
            || ' FROM opera.helper_client_statement_report_view_cache_table c WHERE c.tenant_id = %1$L AND c.business_unit = ''OGP'' AND c.underlying1_id LIKE ''%%TZT%%'''
            || ' AND c.value_date = (SELECT max(value_date) FROM opera.helper_client_statement_report_view_cache_table WHERE tenant_id = %1$L AND business_unit = ''OGP'')', c_tenant)],
        ARRAY['--- | sensitivity: still product master', format(
            'SELECT count(*), count(*) FILTER (WHERE c.lot_mult1::float8 IS DISTINCT FROM (SELECT max(lot_mult)::float8 FROM opera.product_master_table WHERE tenant_id = %1$L AND bbg_product_code = ''TZT'')), ''date '' || max(c.value_date)'
            || ' FROM opera.helper_sensitivity_report_view_cache_table c WHERE c.tenant_id = %1$L AND upper(c.business_unit) = ''OGP'''
            || ' AND c.product_code IN (SELECT unnest(ARRAY[invenio_product_code, bbg_product_code]) FROM opera.product_master_table WHERE tenant_id = %1$L AND bbg_product_code = ''TZT'')', c_tenant)]];

    RAISE NOTICE '--- 2. Are the values right? ---';
    FOR v_i IN 1 .. array_length(v_checks, 1) LOOP
        BEGIN
            EXECUTE v_checks[v_i][2] INTO v_rows, v_wrong, v_detail;
            RAISE NOTICE '% | PR % | rows %, wrong % | %', rpad(CASE WHEN v_rows = 0 THEN 'NOT TESTED' WHEN v_wrong = 0 THEN 'PASS' ELSE 'FAIL' END, 10),
                         rpad(v_checks[v_i][1], 48), v_rows, v_wrong, coalesce(v_detail, '');
        EXCEPTION WHEN OTHERS THEN
            RAISE NOTICE 'ERROR      | PR % | %', rpad(v_checks[v_i][1], 48), SQLERRM;
        END;
    END LOOP;
END
$verify$;
