-- PR 409 by hand: installs the three recon builders with the OGP TZT month hours. Dev only, for testing before the pipeline deploys it.
-- Before this: build with rebuild_tag tzt-before. After this: build with rebuild_tag tzt-after. Undo: tzt-409-rollback.sql.
-- The later Liquibase deploy creates the same functions again, so nothing has to be undone for it.
-- Run the whole file at once (pgAdmin F5 with nothing selected, or DBeaver Alt+X). It is one transaction in pgAdmin: an error changes nothing.
-- Generated from transaction-core develop: PR 409 as merged, and commit e57dc406 before it. Do not edit the functions here, edit them in transaction-core.
SET search_path TO opera, public;

DO $guard$
DECLARE r record; v_md5 text; v_n int;
BEGIN
  IF to_regclass('opera.extract_mult_factor_table') IS NULL THEN
    RAISE EXCEPTION 'opera.extract_mult_factor_table is missing: deploy develop (tzt-v2 pricing view) first. Nothing was changed.';
  END IF;
  SELECT count(*) INTO v_n FROM opera.extract_mult_factor_table;
  IF v_n <> 12 THEN RAISE EXCEPTION 'extract_mult_factor_table has % rows, expected 12. Nothing was changed.', v_n; END IF;
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'opera' AND table_name = 'recon_refresh_run' AND column_name = 'stage_timings') THEN
    RAISE EXCEPTION 'recon_refresh_run.stage_timings is missing: this database is older than settle v13. Nothing was changed.';
  END IF;
  FOR r IN SELECT * FROM (VALUES
                       ('recon_materialize_settle', '9309148cc1ad174d0897b9ad87c08544', '7dc754adce09d77e7edd733c4ab151f6'),
                       ('recon_materialize_traders', '5805a375b2e1d75192c337a3f53f78a2', 'efe67f7e5ff6cf39b5f07602d4cbc2a1'),
                       ('recon_materialize_actual', '3ab019d2a78a88f96e763a58d38563cb', 'f4c436ece589882ca47477eff535ee2e')) x(fn, expected_now, target)
  LOOP
    SELECT count(*), max(md5(replace(p.prosrc, chr(13), ''))) INTO v_n, v_md5
    FROM pg_proc p WHERE p.pronamespace = 'opera'::regnamespace AND p.proname = r.fn;
    IF v_n <> 1 THEN RAISE EXCEPTION '% exists % times in schema opera, expected once. Nothing was changed.', r.fn, v_n; END IF;
    IF v_md5 = r.target THEN RAISE NOTICE '%: this version is already installed', r.fn;
    ELSIF v_md5 <> r.expected_now THEN
      RAISE EXCEPTION '%: the installed function is neither the expected version nor this one (somebody changed it, or the database is on another release). Nothing was changed.', r.fn;
    END IF;
  END LOOP;
END $guard$;

-- TZT (OGP): lot_mult1 / mult_factor come from extract_mult_factor_table (hours per month, +24 Feb of years 28/32/36/40),
-- same rule as helper_settle_pricing_and_traders_pricing_view (tzt-v2). All other products/BUs unchanged (pm1 values).
-- A TZT id without a valid month letter gives NULL, as in that view, not the product master 744.
-- recon_materialize_settle v13 = v12 + two changes (11 Dec 2026, analysis/recon-settle-performance/OPTIMISATION_PLAN.md). Same signature, same rows, builder_version stays 10.
--  1. The insert writes trade_id with the business-unit suffix and currency / p2_name with GBB->GBP, ERR->EUR, exactly as the first UPDATE of
--     recon_postprocess_settle v6 did (same CASE, same run business_unit, p2_name kept when the run has NORMALISE_CURRENCY_EXCEPT_P2_NAME).
--     That UPDATE rewrote all 1.2 M CFS rows a second time (updated_timestamp is indexed, so no HOT update): about 40 s and 1.2 M dead rows per run.
--     recon_postprocess_settle v7 now updates only rows that still need it, which is none after this builder.
--     updated_by / updated_timestamp: the insert already writes the run's requested_by and current_timestamp, the values the UPDATE set.
--  2. Step times: each stage's milliseconds are collected and written to recon_refresh_run.stage_timings (jsonb) at the end, in the same transaction,
--     e.g. {"rb_fy": 1200, ..., "insert": 61000, "materialise_total": 98000}. The refresh service adds postprocess, validate and publish.
-- (v12 text follows)
-- recon_materialize_settle v12 = v11 + speed step 3/5 and progress (11 Dec 2026, analysis/recon-settle-performance/OPTIMISATION_PLAN.md,
--  plans from compare-db-tool rules recon-slow-03/04 on dev). Same signature, same rows, builder_version stays 10.
--  1. rb_fx: the USDINN FBIL rate is an uncorrelated scalar subquery on the same day_rates CTE (one InitPlan, evaluated once).
--     v11 joined day_rates on a constant (no join column), a nested loop that rescanned the 3,152 rate rows for each of 1,231,729
--     CFS trades: 236 of 283 s. day_rates has at most one row per uid, so the same value or NULL is used: same rows. Reading it inside
--     the rb_fx statement keeps all three rates (conversion, underlying, USDINN) in one statement snapshot, as in v11.
--  2. rb_siv: every dated lookup also has value_date = v_date (h.value_date is always v_date) and nested loops are allowed for this one
--     statement, so the date indexes are used. Rule recon-slow-04: 11.6 s; v11 shape was 220 s (9 Dec) and over 30 min with unanalysed inputs.
--  3. Progress: the session's application_name is set to 'recon <run_id> <step>/20 <stage>' when a stage starts and to
--     'recon <run_id> postprocess' at the end (set_config local: it is reset at commit or rollback). Readable from pg_stat_activity
--     while the refresh runs; no table write, so nothing to roll back.
-- (v11 text follows)
-- recon_materialize_settle v11 = v10 + the DELETE of the run's old rows filters on tenant_id, business_unit, settlement_date and run_id (10 Dec 2026, speed step 2),
--  so it uses index ix_recon_settle_published (tenant_id, business_unit, settlement_date, run_id) instead of scanning recon_settle_snapshot. The values are the ones
--  this function writes on every row (v_tenant, v_bu, v_settlement_date), so the same rows are deleted. Nothing else changes.
-- recon_materialize_settle v10 = v9 + two changes (10 Dec 2026). Same signature. builder_version is now 10 (v9 wrote 8).
--  1. premium_paid = original_lots x ORIGINAL premium x mult_factor (v9 used current_premium). Live legacy sp_helper_settle_p_and_g_cache_table_creation_<bu>
--     writes premium_paid = original_premium_paid (cfs, orm, rov, grn, osg; minus for cto, gpc via postprocess; 0 for the zero group via postprocess).
--     Proven on dev and UAT with compare-db-tool rules recon-pp-01/02: CFS 4 Dec legacy -8,247,206.22 = new with original premium; v9 gave 19,093,348.43.
--  2. instrument_class and instrument_family from derivative_type_table (tenant, lower(derivative_type), status active), as Pramod's branch
--     fix/recon-instrument-classification (521645b). Rule recon-instr-01: 105 active rows, 105 distinct types, no duplicates on dev and UAT, so no fan-out.
-- (v9 text follows)
-- recon_materialize_settle v9 = v8 + G1 case fix: the 'CR USDINN' product test and the 'cs_' type test now ignore case (CS_FUTURE used to get 1/FBIL instead of the helper factor 1).
--  builder_version is now 8 (v8 and older wrote 7 or lower), so a snapshot from this version can be told apart. Nothing else changes.
-- (v8 text follows) recon_materialize_settle v8 = v6/v7 builder plus two rules aligned to the legacy sp_helper_eod_monthend_report_<bu> (compare against the live procedures):
--  G1. CFS and ORM: product code starting 'CR USDINN', fixing not done, curr_mult_type division, not a cs_ or fx option type:
--      fx_nc_factor = 1 / settle_value of underlying 'CR USDINN Spot FBIL' on the value date (legacy WHEN LEFT(product_code,9)='CR USDINN').
--  G8. maturity_date IS NULL and netting_status = 'fully_netted' is Dead whatever the netting date (legacy deal_status).
--  G7 (expired future with no futures_price_table row gets a NULL price) was WITHDRAWN and is not in this file: the expired-future price expression is unchanged.
--  Same signature. Existing snapshots are not corrected: re-run the SETTLE_PRICING refresh for each date needed.
--  2. ORM: live sp_helper_settle_p_and_g_cache_table_creation_orm has no thick rule on mtm-usd (commented out) and the dead fixed future list for cumulative is CM KO only.
--     CFS and ROV (thick on mtm-usd, list CM KO and CM RS) are unchanged and equal the live legacy procedures.
--  3. Netting divide (CFS, ORM, ROV only: the live cache procedures of every other BU have none), as the legacy cache procedures: mtm_usd and cumulative_mtm_usd are divided by fx_nc_factor for not_netted / partially_netted trades whose maturity is after the
--     settlement date and group_type <> 'FXD'. realised and unrealised are NOT divided (legacy takes them from the undivided mtm-usd). builder_version = 7.
-- recon_materialize_settle v4 = v3 + nc_factor, fx_nc_factor, invenio_product_code, product_name, exchange_name, source_trade_id.
-- source_trade_id is the trade id as it exists in the live deal tables (no business-unit suffix); trade_id keeps the suffix added by recon_postprocess_settle.
-- recon_materialize_settle v5 = v4 + view_fx_nc_factor, view_actual_fx_nc_factor (stage 7b, ORM OSG RMC only) + builder_version = 5.
-- Nothing else changes: fx_nc_factor and every computed column (mtm_usd ...) keep the v4 rules.
-- recon_materialize_settle v6 = v5 with stage 7 (rb_fx) corrected to MATLAB: BU-aware product code (fn_recon_invenio_product_code), the full fx_nc_factor_view rules (fn_recon_fx_nc_factor_value) and case-insensitive rate lookups (day_rates). Stage 7b (view_fx_nc_factor, view_actual_fx_nc_factor) and builder_version = 5 are unchanged.
CREATE OR REPLACE FUNCTION recon_materialize_settle(p_run_id uuid)
RETURNS bigint
LANGUAGE plpgsql
SET search_path FROM CURRENT
SET work_mem = '256MB'
SET plan_cache_mode = 'force_custom_plan'
SET jit = off
SET enable_nestloop = off
AS $function$
DECLARE
    v_run              recon_refresh_run%ROWTYPE;
    v_tenant           varchar;
    v_bu               varchar;
    v_date             date;
    v_settlement_date  date;
    v_vdt_max          date;
    v_thick            boolean;
    v_corp_action      boolean;
    v_count            bigint;
    v_t0               timestamptz := clock_timestamp();
    v_t                timestamptz := clock_timestamp();
    v_timings          jsonb := '{}'::jsonb;
    v_bu_suffix        varchar;
    v_keep_p2_name     boolean;
BEGIN
    SELECT * INTO STRICT v_run
    FROM recon_refresh_run
    WHERE uuid = p_run_id
      AND view_type = 'SETTLE_PRICING';

    v_tenant          := v_run.tenant_id;
    v_bu              := upper(trim(v_run.business_unit));
    v_date            := v_run.resolved_value_date;
    v_settlement_date := v_run.resolved_settlement_date;
    v_thick           := recon_run_has_processor(p_run_id, 'APPLY_THICK_FX_RULES');
    v_corp_action     := recon_run_has_processor(p_run_id, 'POPULATE_CORPORATE_ACTION_FIELDS');
    -- v13: as recon_postprocess_settle v6 (business_unit of the run as stored, NORMALISE_CURRENCY_EXCEPT_P2_NAME)
    v_bu_suffix       := v_run.business_unit;
    v_keep_p2_name    := recon_run_has_processor(p_run_id, 'NORMALISE_CURRENCY_EXCEPT_P2_NAME');

    -- BU's current valuation date (helper_barrier_monitoring_view cut-off)
    SELECT MAX(vdt.value_date) INTO v_vdt_max
    FROM valuation_date_table vdt
    WHERE vdt.tenant_id = v_tenant
      AND vdt.business_unit = v_bu;

    PERFORM set_config('application_name', left('recon ' || p_run_id::text || ' 1/20 rb_fy', 63), true);
    IF to_regclass('pg_temp.rb_fy') IS NOT NULL THEN DROP TABLE pg_temp.rb_fy; END IF;

    CREATE TEMP TABLE rb_fy ON COMMIT DROP AS
    WITH fx_fix AS (
        -- one fixing row per trade (latest), only used for the 5 fixing BUs
        SELECT DISTINCT ON (f.trade_id)
               f.trade_id, f.fixing_date, f.fixing_rate
        FROM fixing_table f
        WHERE f.tenant_id = v_tenant
          AND f.business_unit = v_bu
          AND v_bu IN ('OG2','OGP','RBA','RBC','USG')
        ORDER BY f.trade_id, f.fixing_date DESC NULLS LAST
    )
    SELECT
        -- all columns of deal_ticket_table_with_fy_premium_view (SETTLE merges
        -- this "raw" row into the snapshot), same expressions as the view
        cdt.subportfolio, cdt.parent_trade_id, cdt.trade_id, cdt.transaction_date,
        cdt.security_id, cdt.market_action, cdt.original_lots,
        cdt.premium              AS original_premium,
        vfy.financial_year,
        pft.premium              AS current_premium,
        l.active_lots,
        cdt.counterparty_parent, cdt.counterparty_bu, cdt.counterparty_entity,
        cdt.execution_broker, cdt.clearing_broker, cdt.exe_type, cdt.brokerage_rate_type,
        cdt.spcl_rate, cdt.other_remarks, cdt.reconed_with_clearer, cdt.reconed_completed_by,
        cdt.recon_datetimestamp, cdt.contract_number, cdt.instrument, cdt.opt_periodicity,
        cdt.netting_status, cdt.portfolio, cdt.netted_lots, cdt.netting_date,
        cdt.deal_status, cdt.trade_group_type,
        CASE WHEN v_bu IN ('OG2','OGP','RBA','RBC','USG')
             THEN fx.fixing_date ELSE cdt.fixing_date END AS fixing_date,
        CASE WHEN v_bu IN ('OG2','OGP','RBA','RBC','USG')
             THEN fx.fixing_rate ELSE NULL::double precision END AS fixing_rate,
        cdt.is_fixing_done, cdt.trade_source, cdt.trade_category, cdt.prd_category,
        cdt.sw_id, cdt.trader_name, cdt.comment, cdt.strategy, cdt.leg_1, cdt.price_1,
        cdt.leg_2, cdt.price_2, cdt.reference, cdt.port, cdt.premium_1, cdt.ops_unique,
        cdt.business_unit, cdt.tenant_id,
        -- extra, for deal status (not in the view)
        cdt.deal_status          AS ticket_deal_status,
        cdt.reset_status, cdt.reset_date, cdt.subcontract_number, cdt.netting_id
    FROM latest_active_lot l
    JOIN cloned_deal_ticket_table cdt
      ON cdt.tenant_id = l.tenant_id
     AND cdt.business_unit = l.business_unit
     AND cdt.trade_id = l.trade_id
     AND cdt.is_latest_version = 1
    JOIN valuation_financial_year_view vfy
      ON vfy.tenant_id = l.tenant_id
     AND vfy.business_unit = l.business_unit
    JOIN premium_fy_table pft
      ON pft.tenant_id = l.tenant_id
     AND pft.business_unit = l.business_unit
     AND pft.trade_id = l.trade_id
     AND pft.financial_year = vfy.financial_year
    LEFT JOIN fx_fix fx
      ON fx.trade_id = l.trade_id
    WHERE l.tenant_id = v_tenant
      AND l.business_unit = v_bu
      AND cdt.transaction_date < v_date
      AND (   v_bu NOT IN ('ALM','BKR','EBO','GPC','OAD','ODR','OG2','OGP','SPC','STG','TSY','USG')
           OR lower(cdt.subportfolio) NOT LIKE 'conso%');

    ANALYZE pg_temp.rb_fy;
        RAISE NOTICE 'recon_settle % rb_fy: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_timings := v_timings || jsonb_build_object('rb_fy', round(extract(epoch FROM clock_timestamp() - v_t) * 1000)); v_t := clock_timestamp(); PERFORM set_config('application_name', left('recon ' || p_run_id::text || ' 2/20 rb_barrier', 63), true);


    -- =====================================================================
    -- STAGE 2: rb_barrier  - 1 row per security
    -- helper_barrier_monitoring_view semantics: every monitoring row up to
    -- the BU's (current) valuation date, MAX of the breach flags.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_barrier') IS NOT NULL THEN DROP TABLE pg_temp.rb_barrier; END IF;

    CREATE TEMP TABLE rb_barrier ON COMMIT DROP AS
    SELECT bmt.security_id,
           MAX(bmt.isbarrier1_breached) AS isbarrier1_breached,
           MAX(bmt.isbarrier2_breached) AS isbarrier2_breached
    FROM barrier_monitoring_table bmt
    WHERE bmt.tenant_id = v_tenant
      AND bmt.business_unit = v_bu
      AND bmt.value_date <= v_vdt_max
      AND bmt.security_id IN (SELECT f.security_id FROM pg_temp.rb_fy f)
    GROUP BY bmt.security_id;

    ANALYZE pg_temp.rb_barrier;
        RAISE NOTICE 'recon_settle % rb_barrier: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_timings := v_timings || jsonb_build_object('rb_barrier', round(extract(epoch FROM clock_timestamp() - v_t) * 1000)); v_t := clock_timestamp(); PERFORM set_config('application_name', left('recon ' || p_run_id::text || ' 3/20 rb_deal', 63), true);


    -- =====================================================================
    -- STAGE 3: rb_deal  - 1 row per trade
    -- Same columns, CASE and WHERE as recon_deal_status_source,
    -- incl. the reset rule (PF6 PF9 QF1 QF2 RBA RBC RBH). Title case.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_deal') IS NOT NULL THEN DROP TABLE pg_temp.rb_deal; END IF;

    CREATE TEMP TABLE rb_deal ON COMMIT DROP AS
    SELECT
        d.portfolio::text            AS portfolio,
        d.subportfolio::text         AS subportfolio,
        d.parent_trade_id::text      AS parent_trade_id,
        d.trade_id::text             AS trade_id,
        d.transaction_date::date     AS transaction_date,
        d.security_id::text          AS security_id,
        d.market_action::text        AS market_action,
        d.original_lots::numeric     AS original_lots,
        d.original_premium::numeric  AS original_premium,
        d.financial_year::text       AS financial_year,
        d.current_premium::numeric   AS current_premium,
        d.active_lots::numeric       AS active_lots,
        d.counterparty_parent::text  AS counterparty_parent,
        d.contract_number::text      AS contract_number,
        d.instrument::text           AS instrument,
        d.opt_periodicity::text      AS opt_periodicity,
        s.maturity_date::date        AS maturity_date,
        s.derivative_type::text      AS derivative_type,
        s.contract_month::text       AS contract_month,
        s.strike::numeric            AS strike,
        s.barrier1_level::numeric    AS barrier_level,
        (COALESCE(b.isbarrier1_breached, 0) <> 0) AS isbarrier1_breached,
        v_date            AS value_date,
        s.settlement_source::text    AS settlement_source,
        CASE
            WHEN s.maturity_date < v_date
              OR (v_bu IN ('PF6','PF9','QF1','QF2','RBA','RBC','RBH')
                  AND d.reset_status IS NOT NULL AND d.reset_date <= v_date)
              OR (d.netting_status = 'fully_netted' AND d.netting_date <= v_date)
              OR (s.derivative_type ILIKE '%out%' AND COALESCE(b.isbarrier1_breached, 0) <> 0)
              OR (s.maturity_date IS NULL AND d.netting_status = 'fully_netted')
            THEN 'Dead' ELSE 'Live'
        END                          AS deal_status,
        d.execution_broker::text     AS execution_broker,
        d.clearing_broker::text      AS clearing_broker,
        d.exe_type::text             AS exe_type,
        d.brokerage_rate_type::text  AS brokerage_rate_type,
        d.spcl_rate::numeric         AS spcl_rate,
        d.subcontract_number::text   AS subcontract_number,
        d.netting_status::text       AS netting_status,
        d.netting_id::text           AS netting_id,
        d.netted_lots::numeric       AS netted_lots,
        d.fixing_date::date          AS fixing_date,
        d.trade_source::text         AS trade_source,
        d.trade_category::text       AS trade_category,
        d.trader_name::text          AS trader_name,
        -- extra columns for later stages (not in recon_deal_status_source)
        d.is_fixing_done,
        d.ticket_deal_status::text   AS ticket_deal_status
    FROM pg_temp.rb_fy d
    LEFT JOIN cloned_security_info_table s
      ON s.tenant_id = v_tenant
     AND s.business_unit = v_bu
     AND s.security_id = d.security_id
    LEFT JOIN pg_temp.rb_barrier b
      ON b.security_id = d.security_id
    WHERE
          s.maturity_date < v_date
       OR (v_bu IN ('PF6','PF9','QF1','QF2','RBA','RBC','RBH')
           AND d.reset_status IS NOT NULL AND d.reset_date <= v_date)
       OR (d.netting_status = 'fully_netted' AND d.netting_date <= v_date)
       OR (s.derivative_type ILIKE '%out%' AND COALESCE(b.isbarrier1_breached, 0) <> 0)
       OR (
            (v_bu NOT IN ('PF6','PF9','QF1','QF2','RBA','RBC','RBH')
             OR d.reset_status IS NULL OR d.reset_date > v_date)
            AND (
                 s.maturity_date IS NULL
              OR (d.netting_status = 'fully_netted' AND d.netting_date > v_date)
              OR (v_date <= s.maturity_date
                  AND d.netting_status IN ('not_netted','partially_netted')
                  AND (s.derivative_type NOT ILIKE '%out%'
                       OR COALESCE(b.isbarrier1_breached, 0) = 0))
            )
       );

    ANALYZE pg_temp.rb_deal;
        RAISE NOTICE 'recon_settle % rb_deal: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_timings := v_timings || jsonb_build_object('rb_deal', round(extract(epoch FROM clock_timestamp() - v_t) * 1000)); v_t := clock_timestamp(); PERFORM set_config('application_name', left('recon ' || p_run_id::text || ' 4/20 rb_sec', 63), true);


    -- =====================================================================
    -- STAGE 4: run securities and (security, subportfolio) keys
    -- Everything after this point is computed only for these.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_sec') IS NOT NULL THEN DROP TABLE pg_temp.rb_sec; END IF;
    CREATE TEMP TABLE rb_sec ON COMMIT DROP AS
    SELECT DISTINCT d.security_id
    FROM pg_temp.rb_deal d
    WHERE d.security_id IS NOT NULL;
    ANALYZE pg_temp.rb_sec;
        RAISE NOTICE 'recon_settle % rb_sec: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_timings := v_timings || jsonb_build_object('rb_sec', round(extract(epoch FROM clock_timestamp() - v_t) * 1000)); v_t := clock_timestamp(); PERFORM set_config('application_name', left('recon ' || p_run_id::text || ' 5/20 rb_key', 63), true);

    IF to_regclass('pg_temp.rb_key') IS NOT NULL THEN DROP TABLE pg_temp.rb_key; END IF;
    CREATE TEMP TABLE rb_key ON COMMIT DROP AS
    SELECT DISTINCT d.security_id, d.subportfolio
    FROM pg_temp.rb_deal d
    WHERE d.security_id IS NOT NULL
      AND d.subportfolio IS NOT NULL;
    ANALYZE pg_temp.rb_key;
        RAISE NOTICE 'recon_settle % rb_key: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_timings := v_timings || jsonb_build_object('rb_key', round(extract(epoch FROM clock_timestamp() - v_t) * 1000)); v_t := clock_timestamp(); PERFORM set_config('application_name', left('recon ' || p_run_id::text || ' 6/20 rb_group', 63), true);


    -- =====================================================================
    -- STAGE 5: rb_group - trade group per security (unchanged logic)
    -- =====================================================================
    IF to_regclass('pg_temp.rb_group') IS NOT NULL THEN DROP TABLE pg_temp.rb_group; END IF;
    CREATE TEMP TABLE rb_group ON COMMIT DROP AS
    SELECT DISTINCT d.security_id, d.derivative_type,
        CASE
            WHEN d.derivative_type ILIKE 'vanilla%' AND d.settlement_source = 'otc' THEN 'OTC'
            WHEN d.derivative_type ILIKE 'vanilla%' AND d.settlement_source = 'exchange_traded' THEN 'OFUT'
            ELSE t.group_type::text
        END AS group_type
    FROM pg_temp.rb_deal d
    LEFT JOIN derivative_type_table t
      ON t.tenant_id = v_tenant
     AND t.derivative_type = d.derivative_type;
    ANALYZE pg_temp.rb_group;
        RAISE NOTICE 'recon_settle % rb_group: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_timings := v_timings || jsonb_build_object('rb_group', round(extract(epoch FROM clock_timestamp() - v_t) * 1000)); v_t := clock_timestamp(); PERFORM set_config('application_name', left('recon ' || p_run_id::text || ' 7/20 rb_cm', 63), true);


    -- =====================================================================
    -- STAGE 6: rb_pricing - recon_pricing_attributes_source logic,
    -- run securities only. p_actual: TRADERS/SETTLE = false, ACTUAL = true.
    -- Same 21-column DISTINCT as the original.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_cm') IS NOT NULL THEN DROP TABLE pg_temp.rb_cm; END IF;
    CREATE TEMP TABLE rb_cm ON COMMIT DROP AS
    SELECT *
    FROM recon_currency_multiplier_source(
            v_tenant, v_date, false);
    ANALYZE pg_temp.rb_cm;
        RAISE NOTICE 'recon_settle % rb_cm: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_timings := v_timings || jsonb_build_object('rb_cm', round(extract(epoch FROM clock_timestamp() - v_t) * 1000)); v_t := clock_timestamp(); PERFORM set_config('application_name', left('recon ' || p_run_id::text || ' 8/20 rb_pricing', 63), true);

    IF to_regclass('pg_temp.rb_pricing') IS NOT NULL THEN DROP TABLE pg_temp.rb_pricing; END IF;
    CREATE TEMP TABLE rb_pricing ON COMMIT DROP AS
    SELECT DISTINCT
        s.security_id::text            AS security_id,
        u1.underlying_id::text         AS underlying1_id,
        u2.underlying_id::text         AS underlying2_id,
        pm1.bbg_product_code::text     AS product_code1,
        u2.invenio_product_code::text  AS product_code2,
        cm1.curr_mult                  AS curr_mult1,
        cm2.curr_mult                  AS curr_mult2,
        CASE WHEN v_bu = 'OGP' AND pm1.bbg_product_code = 'TZT' THEN
              em.lot_mult::numeric + CASE WHEN em.month_label = 'G' AND right(rtrim(s.underlying1_id), 2) IN ('28','32','36','40') THEN 24 ELSE 0 END
             ELSE pm1.lot_mult::numeric END::numeric AS lot_mult1,
        pm2.lot_mult::numeric          AS lot_mult2,
        cm1.nc_factor                  AS nc_factor1,
        cm2.nc_factor                  AS nc_factor2,
        pm1.is_delta_curr_exp::numeric AS is_delta_curr_exp,
        pm1.is_pnl_curr_exp::numeric   AS is_pnl_curr_exp,
        CASE WHEN v_bu = 'OGP' AND pm1.bbg_product_code = 'TZT' THEN
              em.mult_factor::numeric + CASE WHEN em.month_label = 'G' AND right(rtrim(s.underlying1_id), 2) IN ('28','32','36','40') THEN 24 ELSE 0 END
             ELSE pm1.murex_mult::numeric END::numeric AS mult_factor,
        cm1.murex_nc_factor            AS nc_factor,
        pm1.product_name::text         AS product_name,
        pm1.price_conv_factor::numeric AS conv_factor,
        pm1.asset_class::text          AS asset_class,
        pm1.curr_mult_type::text       AS curr_mult_type,
        pm1.invenio_product_code::text AS invenio_product_code,
        pm1.exchange_name::text        AS exchange_name
    FROM cloned_security_info_table s
    JOIN pg_temp.rb_sec r
      ON r.security_id = s.security_id
    LEFT JOIN underlying_list_table u1
      ON u1.tenant_id = v_tenant AND u1.underlying_id = s.underlying1_id
    LEFT JOIN underlying_list_table u2
      ON u2.tenant_id = v_tenant AND u2.underlying_id = s.underlying2_id
    LEFT JOIN product_master_table pm1
      ON pm1.tenant_id = v_tenant AND pm1.invenio_product_code = s.product_code
    LEFT JOIN extract_mult_factor_table em
      ON v_bu = 'OGP' AND pm1.bbg_product_code = 'TZT'
     AND em.month_label = upper(left(substring(s.underlying1_id FROM '(\S+)\s*$'), 1))
    LEFT JOIN product_master_table pm2
      ON pm2.tenant_id = v_tenant AND pm2.invenio_product_code = u2.invenio_product_code
    LEFT JOIN pg_temp.rb_cm cm1
      ON cm1.invenio_product_code = s.product_code
    LEFT JOIN pg_temp.rb_cm cm2
      ON cm2.invenio_product_code = u2.invenio_product_code
    WHERE s.tenant_id = v_tenant
      AND s.business_unit = v_bu;
    ANALYZE pg_temp.rb_pricing;
        RAISE NOTICE 'recon_settle % rb_pricing: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_timings := v_timings || jsonb_build_object('rb_pricing', round(extract(epoch FROM clock_timestamp() - v_t) * 1000)); v_t := clock_timestamp(); PERFORM set_config('application_name', left('recon ' || p_run_id::text || ' 9/20 rb_fx', 63), true);


    -- =====================================================================
    -- STAGE 7: rb_fx - recon_fx_nc_factor_source logic, run trades only.
    -- Same eligible-deal join (all versions of the trade), CASE, DISTINCT.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_fx') IS NOT NULL THEN DROP TABLE pg_temp.rb_fx; END IF;
    CREATE TEMP TABLE rb_fx ON COMMIT DROP AS
    WITH eligible_deal AS MATERIALIZED (
        SELECT d.trade_id, d.is_fixing_done, d.security_id, s.underlying1_id, s.currency,
               s.derivative_type, s.product_code
        FROM cloned_deal_ticket_table d
        JOIN cloned_security_info_table s
          ON s.tenant_id = d.tenant_id
         AND s.business_unit = d.business_unit
         AND s.security_id = d.security_id
        WHERE d.tenant_id = v_tenant
          AND d.business_unit = v_bu
          AND d.trade_id IN (SELECT x.trade_id FROM pg_temp.rb_deal x)
    ),
    -- the day's rates keyed on upper(underlying_id): MySQL matched underlying_id case-insensitively
    day_rates AS MATERIALIZED (
        SELECT DISTINCT ON (upper(x.underlying_id))
               upper(x.underlying_id) AS uid, x.settle_value
        FROM underlying_settle_value_table x
        WHERE x.tenant_id = v_tenant
          AND x.value_date = v_date
        ORDER BY upper(x.underlying_id), x.underlying_id
    )
    SELECT DISTINCT
        d.trade_id::text AS trade_id,
        CASE WHEN upper(v_bu) IN ('CFS','ORM')
              AND left(upper(d.product_code), 9) = 'CR USDINN'
              AND lower(pm.curr_mult_type) = 'division'
              AND d.is_fixing_done = 0
              AND left(lower(d.derivative_type), 3) <> 'cs_'
              AND lower(d.derivative_type) NOT IN ('fx_vanilla_call','fx_vanilla_put','fx_amer_down_in_call','fx_amer_down_in_put','fx_amer_down_out_call','fx_amer_down_out_put','fx_amer_up_in_call','fx_amer_up_in_put','fx_amer_up_out_call','fx_amer_up_out_put','fx_euro_down_in_call','fx_euro_down_in_put','fx_euro_down_out_call','fx_euro_down_out_put','fx_euro_up_in_call','fx_euro_up_in_put','fx_euro_up_out_call','fx_euro_up_out_put')
             THEN 1 / NULLIF((SELECT u.settle_value::numeric FROM day_rates u WHERE u.uid = 'CR USDINN SPOT FBIL'), 0)  -- v12: once (InitPlan), same snapshot
             ELSE
        fn_recon_fx_nc_factor_value(
            v_bu, d.derivative_type, d.product_code, pm.curr_mult_type, d.is_fixing_done::numeric,
            pm.constant_nc_factor::numeric, pm.constant_curr_mult::numeric, f.fixing_rate::numeric,
            conversion.settle_value::numeric, underlying.settle_value::numeric)::numeric END AS fx_nc_factor
    FROM eligible_deal d
    LEFT JOIN underlying_list_table ul
      ON ul.tenant_id = v_tenant AND ul.underlying_id = d.underlying1_id
    LEFT JOIN product_master_table pm
      ON pm.tenant_id = v_tenant
     AND pm.invenio_product_code = fn_recon_invenio_product_code(
            v_bu, ul.underlying_id, ul.invenio_product_code, d.derivative_type, d.security_id, d.currency)
    LEFT JOIN fixing_table f
      ON f.tenant_id = v_tenant
     AND f.business_unit = v_bu
     AND f.trade_id = d.trade_id
    LEFT JOIN day_rates conversion
      ON conversion.uid = upper(pm.curr_mult_factor)
    LEFT JOIN day_rates underlying
      ON underlying.uid = upper(d.underlying1_id);
    ANALYZE pg_temp.rb_fx;
        RAISE NOTICE 'recon_settle % rb_fx: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_timings := v_timings || jsonb_build_object('rb_fx', round(extract(epoch FROM clock_timestamp() - v_t) * 1000)); v_t := clock_timestamp(); PERFORM set_config('application_name', left('recon ' || p_run_id::text || ' 10/20 rb_vfx', 63), true);

    -- =====================================================================
    -- STAGE 7b: rb_vfx - fx_nc_factor_view, run trades only, ORM OSG RMC.
    -- Stored so helper_settle_pricing_subportfoliovalues_view shape C does not
    -- build fx_nc_factor_view for the whole tenant. Same sources, joins, CASE
    -- and DISTINCT as the view (create-fx-nc-factor-view.xml: CTE b, then
    -- branches 1 to 5, the only branches that hold ORM OSG RMC). Like the view,
    -- the date is the BU's valuation_date_table value_date. One row per trade.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_vfx') IS NOT NULL THEN DROP TABLE pg_temp.rb_vfx; END IF;
    CREATE TEMP TABLE rb_vfx (trade_id text, view_fx_nc_factor double precision, view_actual_fx_nc_factor double precision) ON COMMIT DROP;
    IF v_bu IN ('ORM', 'OSG', 'RMC') THEN
        INSERT INTO pg_temp.rb_vfx (trade_id, view_fx_nc_factor, view_actual_fx_nc_factor)
        SELECT DISTINCT ON (x.trade_id) x.trade_id, x.fx_nc_factor, x.actual_fx_nc_factor
        FROM (
            SELECT DISTINCT
                b.trade_id::text AS trade_id,
                CASE
                    WHEN LOWER(b.derivative_type) IN ('fx_vanilla_call', 'fx_vanilla_put') THEN 1                       -- branch 5
                    WHEN LOWER(b.curr_mult_type) = 'multiplication' AND b.is_fixing_done = 0 THEN 1                      -- branch 1
                    WHEN LOWER(b.curr_mult_type) = 'multiplication' AND b.is_fixing_done = 1                             -- branch 2
                        THEN ((b.constant_nc_factor * b.fixing_rate) / (b.constant_curr_mult * b.settle_by_curr_mult))
                    WHEN LOWER(b.curr_mult_type) = 'division' AND b.is_fixing_done = 0                                   -- branch 3
                        THEN CASE
                            WHEN LOWER(b.business_unit) IN ('orm', 'osg')
                                 AND ( LOWER(LEFT(b.derivative_type, 3)) = 'cs_'
                                    OR LOWER(LEFT(b.product_code, 5)) IN ('cm ko', 'cm ac', 'cm ae', 'cm vv') ) THEN 1
                            WHEN LOWER(b.business_unit) IN ('rmc')
                                 AND ( LOWER(LEFT(b.derivative_type, 3)) = 'cs_'
                                    OR LOWER(LEFT(b.product_code, 5)) IN ('cm ko', 'cm ac', 'cm ae', 'cm vv', 'im rt', 'cm sh', 'cm ak', 'cm bp')
                                    OR LOWER(LEFT(b.product_code, 6)) IN ('cm pal', 'cm zrr', 'cm bdr') ) THEN 1
                            ELSE (b.constant_nc_factor / b.settle_by_underlying) END
                    WHEN LOWER(b.curr_mult_type) = 'division' AND b.is_fixing_done = 1                                   -- branch 4
                        THEN (b.constant_nc_factor / b.fixing_rate)
                END AS fx_nc_factor,
                CASE WHEN LOWER(b.business_unit) IN ('rba', 'rbc', 'rmc') THEN
                    CASE
                        WHEN LOWER(b.derivative_type) IN ('fx_vanilla_call', 'fx_vanilla_put') THEN 1
                        WHEN LOWER(b.curr_mult_type) = 'multiplication' AND b.is_fixing_done = 0 THEN 1
                        WHEN LOWER(b.curr_mult_type) = 'multiplication' AND b.is_fixing_done = 1
                            THEN ((b.constant_nc_factor * b.fixing_rate) / (b.constant_curr_mult * b.actual_by_curr_mult))
                        WHEN LOWER(b.curr_mult_type) = 'division' AND b.is_fixing_done = 0
                            THEN CASE
                                WHEN LOWER(b.business_unit) IN ('rmc')
                                     AND ( LOWER(LEFT(b.derivative_type, 3)) = 'cs_'
                                        OR LOWER(LEFT(b.product_code, 5)) IN ('cm ko', 'cm ac', 'cm ae', 'cm vv', 'im rt', 'cm sh', 'cm ak', 'cm bp')
                                        OR LOWER(LEFT(b.product_code, 6)) IN ('cm pal', 'cm zrr', 'cm bdr') ) THEN 1
                                ELSE (b.constant_nc_factor / b.actual_by_underlying) END
                        WHEN LOWER(b.curr_mult_type) = 'division' AND b.is_fixing_done = 1
                            THEN (b.constant_nc_factor / b.fixing_rate)
                    END
                END AS actual_fx_nc_factor
            FROM (
                SELECT DISTINCT d.tenant_id, d.business_unit, d.trade_id, d.is_fixing_done, si.derivative_type, si.product_code,
                       pm.curr_mult_type, pm.constant_nc_factor, pm.constant_curr_mult, ft.fixing_rate,
                       usv_cm.settle_value AS settle_by_curr_mult, usv_u1.settle_value AS settle_by_underlying,
                       uav_cm.settle_value AS actual_by_curr_mult, uav_u1.settle_value AS actual_by_underlying
                FROM deal_ticket_table_with_fy_premium_view d
                JOIN valuation_date_table v ON v.tenant_id = d.tenant_id AND v.business_unit = d.business_unit
                LEFT JOIN security_info_table si
                       ON si.tenant_id = d.tenant_id AND si.business_unit = d.business_unit AND si.security_id = d.security_id
                LEFT JOIN helper_invenio_product_code hipc
                       ON hipc.tenant_id = si.tenant_id AND hipc.business_unit = si.business_unit AND hipc.security_id = si.security_id
                LEFT JOIN product_master_table pm ON pm.tenant_id = si.tenant_id AND pm.invenio_product_code = hipc.invenio_product_code
                LEFT JOIN fixing_table ft ON ft.tenant_id = d.tenant_id AND ft.business_unit = d.business_unit AND ft.trade_id = d.trade_id
                LEFT JOIN underlying_settle_value_table usv_cm
                       ON usv_cm.tenant_id = pm.tenant_id AND usv_cm.underlying_id = pm.curr_mult_factor AND usv_cm.value_date = v.value_date
                LEFT JOIN underlying_settle_value_table usv_u1
                       ON usv_u1.tenant_id = si.tenant_id AND usv_u1.underlying_id = si.underlying1_id AND usv_u1.value_date = v.value_date
                LEFT JOIN underlying_actual_value_table uav_cm
                       ON uav_cm.tenant_id = pm.tenant_id AND uav_cm.underlying_id = pm.curr_mult_factor AND uav_cm.value_date = v.value_date
                LEFT JOIN underlying_actual_value_table uav_u1
                       ON uav_u1.tenant_id = si.tenant_id AND uav_u1.underlying_id = si.underlying1_id AND uav_u1.value_date = v.value_date
                WHERE d.tenant_id = v_tenant
                  AND d.business_unit = v_bu
                  AND LOWER(d.business_unit) IN ('cfs', 'rov', 'cto', 'orm', 'osg', 'rmc')
                  AND d.trade_id IN (SELECT r.trade_id FROM pg_temp.rb_deal r)
            ) b
            WHERE LOWER(b.derivative_type) IN ('fx_vanilla_call', 'fx_vanilla_put')
               OR ( LOWER(b.derivative_type) NOT IN ('fx_vanilla_call', 'fx_vanilla_put')
                    AND LOWER(b.curr_mult_type) IN ('multiplication', 'division')
                    AND b.is_fixing_done IN (0, 1) )
        ) x
        ORDER BY x.trade_id, x.fx_nc_factor, x.actual_fx_nc_factor;
    END IF;
    ANALYZE pg_temp.rb_vfx;
        RAISE NOTICE 'recon_settle % rb_vfx: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_timings := v_timings || jsonb_build_object('rb_vfx', round(extract(epoch FROM clock_timestamp() - v_t) * 1000)); v_t := clock_timestamp(); PERFORM set_config('application_name', left('recon ' || p_run_id::text || ' 11/20 rb_hsi', 63), true);



    -- =====================================================================
    -- STAGE 8a (SETTLE): rb_hsi - helper_security_info_view for the run's
    -- securities on the run date. The settlement view's status = 'Active'
    -- filter is applied here. The helper's two vol-surface joins that
    -- project no column are left out: under DISTINCT they cannot change rows.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_hsi') IS NOT NULL THEN DROP TABLE pg_temp.rb_hsi; END IF;
    CREATE TEMP TABLE rb_hsi ON COMMIT DROP AS
    SELECT DISTINCT
        csi.security_id, v.value_date, v.settlement_date,
        csi.strike, csi.strike1, csi.strike2, csi.vol1_id, csi.vol2_id, csi.maturity_date,
        csi.derivative_type, csi.settlement_type, csi.underlying1_id, csi.underlying2_id,
        csi.quanto_type, csi.settlement_source, csi.barrier_type, csi.barrier_obs_type,
        csi.barrier1_level, csi.barrier1_obs_startdate, csi.barrier1_obs_enddate, csi.barrier1_rebate,
        b.isbarrier1_breached,
        csi.barrier2_level, csi.barrier2_obs_startdate, csi.barrier2_obs_enddate, csi.barrier2_rebate,
        b.isbarrier2_breached,
        csi.averaging_frequency, csi.averaging_startdate, csi.averaging_enddate, savg.average_till_now,
        csi.accumulation_frequency, csi.accumulation_startdate, csi.accumulation_enddate, sacc.accumulation_till_now,
        csi.currency, pmt.tick_size, ult.asset_class, pmt.invenio_product_code, csi.status,
        csi.business_unit, csi.tenant_id
    FROM pg_temp.rb_sec r
    JOIN cloned_security_info_table csi
      ON csi.tenant_id = v_tenant
     AND csi.business_unit = v_bu
     AND csi.security_id = r.security_id
     AND csi.status = 'Active'
    JOIN valuation_date_table v
      ON v.tenant_id = v_tenant
     AND v.business_unit = v_bu
     AND v.value_date = v_date
    LEFT JOIN pg_temp.rb_barrier b
      ON b.security_id = csi.security_id
    LEFT JOIN security_accumulation_till_now_monitoring_table sacc
      ON sacc.tenant_id = csi.tenant_id AND sacc.business_unit = csi.business_unit
     AND sacc.security_id = csi.security_id AND sacc.value_date = v.value_date
    LEFT JOIN security_average_till_now_monitoring_table savg
      ON savg.tenant_id = csi.tenant_id AND savg.business_unit = csi.business_unit
     AND savg.security_id = csi.security_id AND savg.value_date = v.value_date
    LEFT JOIN underlying_list_table ult
      ON ult.tenant_id = csi.tenant_id AND ult.underlying_id = csi.underlying1_id
    LEFT JOIN product_master_table pmt
      ON pmt.tenant_id = csi.tenant_id AND pmt.invenio_product_code = ult.invenio_product_code;
    ANALYZE pg_temp.rb_hsi;
        RAISE NOTICE 'recon_settle % rb_hsi: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_timings := v_timings || jsonb_build_object('rb_hsi', round(extract(epoch FROM clock_timestamp() - v_t) * 1000)); v_t := clock_timestamp(); PERFORM set_config('application_name', left('recon ' || p_run_id::text || ' 12/20 rb_siv', 63), true);


    -- =====================================================================
    -- STAGE 8b (SETTLE): rb_siv - input_security_settlement_value_view logic
    -- on rb_hsi. Same columns, joins (incl. the untenanted call/put mapping)
    -- and DISTINCT.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_siv') IS NOT NULL THEN DROP TABLE pg_temp.rb_siv; END IF;
    PERFORM set_config('enable_nestloop', 'on', true);   -- v12: index lookups for this statement only
    CREATE TEMP TABLE rb_siv ON COMMIT DROP AS
    SELECT DISTINCT
        h.tenant_id, h.business_unit, h.security_id, sp.settlement_price, h.currency, h.value_date,
        h.maturity_date AS maturity, h.derivative_type AS opt_type,
        h.underlying1_id AS p1_name, h.underlying2_id AS p2_name,
        u1.settle_value AS p1_settleprice, u2.settle_value AS p2_settleprice,
        CASE WHEN v_bu = 'RMC' THEN u1.risk_free_rate
             WHEN v_bu = 'TSY' THEN CASE WHEN h.derivative_type ILIKE 'equity%' THEN u1.risk_free_rate ELSE 0::double precision END
             ELSE CASE WHEN h.derivative_type ILIKE '%_disc_%' THEN u1.risk_free_rate ELSE 0::double precision END
        END AS rf_rate1,
        u2.risk_free_rate AS rf_rate2, u1.div_yield AS p1_div_yield, u2.div_yield AS p2_div_yield,
        h.strike, sv1.settle_vol AS p1_vol, sv2.settle_vol AS p2_vol,
        h.vol1_id, h.vol2_id, h.strike1, h.strike2, sc.correlation AS correl_12,
        h.tick_size, h.quanto_type, h.barrier_type, h.barrier_obs_type,
        h.barrier1_level, h.barrier1_obs_startdate AS barrier1_obs_sd, h.barrier1_obs_enddate AS barrier1_obs_ed,
        h.barrier1_rebate, h.isbarrier1_breached AS isbarrier1breached,
        h.barrier2_level, h.barrier2_obs_startdate AS barrier2_obs_sd, h.barrier2_obs_enddate AS barrier2_obs_ed,
        h.barrier2_rebate, h.isbarrier2_breached AS isbarrier2breached,
        h.averaging_frequency AS avg_freq, h.averaging_startdate AS avg_sd, h.averaging_enddate AS avg_ed,
        h.average_till_now AS avg_till_now,
        h.accumulation_frequency AS accum_freq, h.accumulation_startdate AS accum_sd, h.accumulation_enddate AS accum_ed,
        h.accumulation_till_now AS accum_till_now,
        h.settlement_source, h.settlement_date,
        u1.settle_value * cm.const_curr_mult_factor AS cs_asset_price,
        fxm.fixing_date,
        ua.settle_value AS p1_actual_settleprice,
        ua.settle_value * cm.const_curr_mult_factor AS cs_actual_asset_price
    FROM pg_temp.rb_hsi h
    LEFT JOIN derivative_type_call_put_id_mapping_table cpm          -- no tenant filter, as in the view
      ON upper(cpm.derivative_type) = upper(h.derivative_type)
    LEFT JOIN settlement_price_table sp
      ON sp.tenant_id = h.tenant_id AND sp.security_id = h.security_id AND sp.value_date = h.value_date AND sp.value_date = v_date
    LEFT JOIN settlement_vol_surf_table sv1
      ON sv1.tenant_id = h.tenant_id AND sv1.vol_id = h.vol1_id AND sv1.strike = h.strike1
     AND sv1.value_date = h.value_date AND sv1.value_date = v_date AND upper(sv1.call_put_id) = upper(cpm.call_put_id)
    LEFT JOIN cloned_settlement_vol_surf_table sv2
      ON sv2.tenant_id = h.tenant_id AND sv2.vol_id = h.vol2_id AND sv2.strike = h.strike2
     AND sv2.value_date = h.value_date AND sv2.value_date = v_date AND upper(sv2.call_put_id) = upper(cpm.call_put_id)
    LEFT JOIN underlying_settle_value_table u1
      ON u1.tenant_id = h.tenant_id AND u1.underlying_id = h.underlying1_id AND u1.value_date = h.value_date AND u1.value_date = v_date
    LEFT JOIN cloned_underlying_settle_value_table u2
      ON u2.tenant_id = h.tenant_id AND u2.underlying_id = h.underlying2_id AND u2.value_date = h.value_date AND u2.value_date = v_date
    LEFT JOIN settlement_correl_surf_table sc
      ON sc.tenant_id = h.tenant_id AND sc.vol_id_1 = h.vol1_id AND sc.vol_id_2 = h.vol2_id
     AND sc.strike = h.strike AND upper(sc.call_put_flag) = upper(h.derivative_type)
     AND sc.value_date = h.value_date AND sc.value_date = v_date
    LEFT JOIN composwap_mapping_table cm
      ON cm.tenant_id = h.tenant_id AND cm.product_code = h.invenio_product_code
     AND cm.currency = h.currency AND cm.status = 'Active'
     AND v_bu IN ('CFS','CTO','GRN','ORM','OSG','RMC','ROV')
    LEFT JOIN fxoption_maturity_date_table fxm
      ON fxm.tenant_id = h.tenant_id AND fxm.business_unit = h.business_unit
     AND fxm.security_id = h.security_id
     AND v_bu IN ('CFS','CTO','GRN','ORM','OSG','RMC','ROV')
    LEFT JOIN underlying_actual_value_table ua
      ON ua.tenant_id = h.tenant_id AND ua.underlying_id = h.underlying1_id
     AND ua.value_date = h.value_date AND ua.value_date = v_date AND v_bu = 'RMC';
    PERFORM set_config('enable_nestloop', 'off', true);
    ANALYZE pg_temp.rb_siv;
        RAISE NOTICE 'recon_settle % rb_siv: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_timings := v_timings || jsonb_build_object('rb_siv', round(extract(epoch FROM clock_timestamp() - v_t) * 1000)); v_t := clock_timestamp(); PERFORM set_config('application_name', left('recon ' || p_run_id::text || ' 13/20 rb_sv', 63), true);


    -- =====================================================================
    -- STAGE 8c (SETTLE): values, vols, futures price, fixing, structure,
    -- corporate actions - run keys only. Fixing / structure: all matching
    -- rows, exactly like the current joins.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_sv') IS NOT NULL THEN DROP TABLE pg_temp.rb_sv; END IF;
    CREATE TEMP TABLE rb_sv ON COMMIT DROP AS
    SELECT sv.*
    FROM security_settlement_value_table sv
    JOIN pg_temp.rb_sec r ON r.security_id = sv.security_id
    WHERE sv.tenant_id = v_tenant AND sv.business_unit = v_bu
      AND sv.value_date = v_date;
    ANALYZE pg_temp.rb_sv;
        RAISE NOTICE 'recon_settle % rb_sv: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_timings := v_timings || jsonb_build_object('rb_sv', round(extract(epoch FROM clock_timestamp() - v_t) * 1000)); v_t := clock_timestamp(); PERFORM set_config('application_name', left('recon ' || p_run_id::text || ' 14/20 rb_scv', 63), true);

    IF to_regclass('pg_temp.rb_scv') IS NOT NULL THEN DROP TABLE pg_temp.rb_scv; END IF;
    CREATE TEMP TABLE rb_scv ON COMMIT DROP AS
    SELECT cv.*
    FROM calculated_settle_vol_table cv
    JOIN pg_temp.rb_sec r ON r.security_id = cv.security_id
    WHERE cv.tenant_id = v_tenant AND cv.business_unit = v_bu;
    ANALYZE pg_temp.rb_scv;
        RAISE NOTICE 'recon_settle % rb_scv: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_timings := v_timings || jsonb_build_object('rb_scv', round(extract(epoch FROM clock_timestamp() - v_t) * 1000)); v_t := clock_timestamp(); PERFORM set_config('application_name', left('recon ' || p_run_id::text || ' 15/20 rb_fp', 63), true);

    IF to_regclass('pg_temp.rb_fp') IS NOT NULL THEN DROP TABLE pg_temp.rb_fp; END IF;
    CREATE TEMP TABLE rb_fp ON COMMIT DROP AS
    SELECT s.security_id, x.last_price
    FROM cloned_security_info_table s
    JOIN pg_temp.rb_sec r ON r.security_id = s.security_id
    JOIN opera.futures_price_table x
      ON x.tenant_id = v_tenant
     AND x.underlying_id = s.underlying1_id
     AND x.value_date = s.maturity_date
    WHERE s.tenant_id = v_tenant AND s.business_unit = v_bu;
    ANALYZE pg_temp.rb_fp;
        RAISE NOTICE 'recon_settle % rb_fp: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_timings := v_timings || jsonb_build_object('rb_fp', round(extract(epoch FROM clock_timestamp() - v_t) * 1000)); v_t := clock_timestamp(); PERFORM set_config('application_name', left('recon ' || p_run_id::text || ' 16/20 rb_fpx', 63), true);

    IF to_regclass('pg_temp.rb_fpx') IS NOT NULL THEN DROP TABLE pg_temp.rb_fpx; END IF;
    CREATE TEMP TABLE rb_fpx ON COMMIT DROP AS
    SELECT DISTINCT ON (s.security_id) s.security_id, x.last_price
    FROM cloned_security_info_table s
    JOIN pg_temp.rb_sec r ON r.security_id = s.security_id
    JOIN opera.futures_price_table x
      ON x.tenant_id = v_tenant
     AND x.underlying_id = s.security_id
     AND x.value_date = s.maturity_date
    WHERE s.tenant_id = v_tenant AND s.business_unit = v_bu
      AND ((lower(s.derivative_type) IN ('fx_vanilla_call','fx_vanilla_put') AND v_bu IN ('CFS','CTO','ORM','OSG','RMC','ROV'))
        OR (lower(s.derivative_type) IN ('fx_amer_down_in_call','fx_amer_down_in_put','fx_amer_down_out_call','fx_amer_down_out_put','fx_amer_up_in_call','fx_amer_up_in_put','fx_amer_up_out_call','fx_amer_up_out_put') AND v_bu IN ('CFS','ORM')))
    ORDER BY s.security_id;
    ANALYZE pg_temp.rb_fpx;
        RAISE NOTICE 'recon_settle % rb_fpx: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_timings := v_timings || jsonb_build_object('rb_fpx', round(extract(epoch FROM clock_timestamp() - v_t) * 1000)); v_t := clock_timestamp(); PERFORM set_config('application_name', left('recon ' || p_run_id::text || ' 17/20 rb_fixing', 63), true);

    IF to_regclass('pg_temp.rb_fixing') IS NOT NULL THEN DROP TABLE pg_temp.rb_fixing; END IF;
    CREATE TEMP TABLE rb_fixing ON COMMIT DROP AS
    SELECT f.trade_id, f.fixing_rate
    FROM fixing_table f
    WHERE f.tenant_id = v_tenant AND f.business_unit = v_bu
      AND f.trade_id IN (SELECT d.trade_id FROM pg_temp.rb_deal d);
    ANALYZE pg_temp.rb_fixing;
        RAISE NOTICE 'recon_settle % rb_fixing: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_timings := v_timings || jsonb_build_object('rb_fixing', round(extract(epoch FROM clock_timestamp() - v_t) * 1000)); v_t := clock_timestamp(); PERFORM set_config('application_name', left('recon ' || p_run_id::text || ' 18/20 rb_structure', 63), true);

    IF to_regclass('pg_temp.rb_structure') IS NOT NULL THEN DROP TABLE pg_temp.rb_structure; END IF;
    CREATE TEMP TABLE rb_structure ON COMMIT DROP AS
    SELECT st.*
    FROM recon_structure_name_source(v_tenant, v_bu) st
    WHERE st.contract_number IN (SELECT d.contract_number FROM pg_temp.rb_deal d);
    ANALYZE pg_temp.rb_structure;
        RAISE NOTICE 'recon_settle % rb_structure: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_timings := v_timings || jsonb_build_object('rb_structure', round(extract(epoch FROM clock_timestamp() - v_t) * 1000)); v_t := clock_timestamp(); PERFORM set_config('application_name', left('recon ' || p_run_id::text || ' 19/20 rb_ca', 63), true);

    -- latest corporate action per trade, only if the run has the processor
    IF to_regclass('pg_temp.rb_ca') IS NOT NULL THEN DROP TABLE pg_temp.rb_ca; END IF;
    CREATE TEMP TABLE rb_ca ON COMMIT DROP AS
    SELECT DISTINCT ON (x.trade_id)
           x.trade_id, x.corporate_action_type, x.corporate_action_id,
           x.corporate_action_valuation_date, x.corporate_action_execution_date,
           x.corporate_action_value, x.corporate_action_withholding_tax
    FROM recon_corporate_action_input x
    WHERE v_corp_action
      AND x.tenant_id = v_tenant AND x.business_unit = v_bu
      AND x.corporate_action_valuation_date <= v_date
      AND x.trade_id IN (SELECT d.trade_id FROM pg_temp.rb_deal d)
    ORDER BY x.trade_id, x.corporate_action_valuation_date DESC;
    ANALYZE pg_temp.rb_ca;
        RAISE NOTICE 'recon_settle % rb_ca: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_timings := v_timings || jsonb_build_object('rb_ca', round(extract(epoch FROM clock_timestamp() - v_t) * 1000)); v_t := clock_timestamp(); PERFORM set_config('application_name', left('recon ' || p_run_id::text || ' 20/20 insert', 63), true);


    -- =====================================================================
    -- STAGE 9 (SETTLE): final INSERT into recon_settle_snapshot
    -- Explicit columns replace to_jsonb(d)||raw||s||iv||a||build_object and
    -- jsonb_populate_record. Per column the highest-priority source wins
    -- when its row exists:  computed > a > iv > s > raw > d.
    -- ep (settle price) and the thick-FX rules are as in the original.
    -- =====================================================================
    DELETE FROM recon_settle_snapshot WHERE tenant_id = v_tenant AND business_unit = v_bu AND settlement_date = v_settlement_date AND run_id = p_run_id;

    INSERT INTO recon_settle_snapshot (
        uuid,
        run_id,
        tenant_id,
        business_unit,
        settlement_date,
        asset_class,
        group_type,
        trade_id,
        source_trade_id,
        parent_trade_id,
        instrument,
        portfolio,
        subportfolio,
        product_code,
        value_date,
        security_id,
        derivative_type,
        instrument_class,
        instrument_family,
        counterparty_parent,
        contract_number,
        currency,
        transaction_date,
        maturity_date,
        contract_month,
        p1_name,
        p2_name,
        p1_settleprice,
        p2_settleprice,
        strike,
        barrier1_level,
        vol1_id,
        vol2_id,
        p1_vol,
        p2_vol,
        correl_12,
        barrier1_hit,
        deal_status,
        market_action,
        original_lots,
        active_lots,
        lot_mult1,
        curr_mult1,
        mult_factor,
        nc_factor,
        fx_nc_factor,
        invenio_product_code,
        product_name,
        exchange_name,
        view_fx_nc_factor,
        view_actual_fx_nc_factor,
        builder_version,
        option_settlement_price,
        current_premium,
        original_premium,
        settle_price,
        settle_delta_1,
        settle_delta_2,
        settle_gamma_11,
        settle_gamma_12,
        settle_gamma_21,
        settle_gamma_22,
        settle_vega_1,
        settle_vega_2,
        settle_theta,
        settle_chi,
        settle_delta_curr_exp,
        settle_pnl_curr_exp,
        mtm_usd,
        mtm_nc,
        cumulative_mtm_usd,
        cumulative_mtm_nc,
        realised_mtm_usd,
        unrealised_mtm_usd,
        realised_mtm_nc,
        unrealised_mtm_nc,
        premium_paid,
        market_value,
        realised_cash_balance,
        unrealised_cash_balance,
        execution_broker,
        clearing_broker,
        exe_type,
        brokerage_rate_type,
        spcl_rate,
        opt_periodicity,
        subcontract_number,
        netting_status,
        netting_id,
        netted_lots,
        trade_source,
        comment,
        strategy,
        leg_1,
        price_1,
        leg_2,
        price_2,
        reference,
        port,
        premium_1,
        trade_category,
        trader_name,
        fixing_date,
        fixing_rate,
        structure_name,
        prd_category,
        sw_id,
        is_fixing_done,
        mtm_cny,
        cumulative_mtm_cny,
        realised_mtm_cny,
        unrealised_mtm_cny,
        corporate_action_type,
        corporate_action_id,
        corporate_action_valuation_date,
        corporate_action_execution_date,
        corporate_action_value,
        corporate_action_withholding_tax,
        new_current_premium,
        new_trade_id,
        h_p,
        created_by,
        updated_by,
        created_timestamp,
        updated_timestamp
    )
    SELECT
        (gen_random_uuid())::uuid AS uuid,
        (p_run_id)::uuid AS run_id,
        (v_tenant)::varchar AS tenant_id,
        (v_bu)::varchar AS business_unit,
        (v_settlement_date)::date AS settlement_date,
        (CASE WHEN a.security_id IS NOT NULL THEN a.asset_class END)::varchar AS asset_class,
        (tg.group_type)::varchar AS group_type,
        (CASE WHEN (CASE WHEN raw.trade_id IS NOT NULL THEN raw.trade_id ELSE d.trade_id END) IS NULL
                OR (CASE WHEN raw.trade_id IS NOT NULL THEN raw.trade_id ELSE d.trade_id END) LIKE '%-' || v_bu_suffix
              THEN (CASE WHEN raw.trade_id IS NOT NULL THEN raw.trade_id ELSE d.trade_id END)
              ELSE (CASE WHEN raw.trade_id IS NOT NULL THEN raw.trade_id ELSE d.trade_id END) || '-' || v_bu_suffix END)::varchar AS trade_id,   -- v13: suffix (was postprocess)
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.trade_id ELSE d.trade_id END)::varchar AS source_trade_id,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.parent_trade_id ELSE d.parent_trade_id END)::varchar AS parent_trade_id,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.instrument ELSE d.instrument END)::varchar AS instrument,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.portfolio ELSE d.portfolio END)::varchar AS portfolio,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.subportfolio ELSE d.subportfolio END)::varchar AS subportfolio,
        (a.product_code1)::varchar AS product_code,
        (v_date)::date AS value_date,
        (CASE WHEN a.security_id IS NOT NULL THEN a.security_id ELSE CASE WHEN iv.security_id IS NOT NULL THEN iv.security_id ELSE CASE WHEN s.security_id IS NOT NULL THEN s.security_id ELSE CASE WHEN raw.trade_id IS NOT NULL THEN raw.security_id ELSE d.security_id END END END END)::varchar AS security_id,
        (CASE WHEN s.security_id IS NOT NULL THEN s.derivative_type ELSE d.derivative_type END)::varchar AS derivative_type,
        dt.instrument_class::varchar AS instrument_class,
        dt.instrument_family::varchar AS instrument_family,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.counterparty_parent ELSE d.counterparty_parent END)::varchar AS counterparty_parent,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.contract_number ELSE d.contract_number END)::varchar AS contract_number,
        replace(replace((CASE WHEN iv.security_id IS NOT NULL THEN iv.currency ELSE CASE WHEN s.security_id IS NOT NULL THEN s.currency END END)::varchar, 'GBB', 'GBP'), 'ERR', 'EUR')::varchar AS currency,   -- v13 (was postprocess)
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.transaction_date ELSE d.transaction_date END)::date AS transaction_date,
        (CASE WHEN s.security_id IS NOT NULL THEN s.maturity_date ELSE d.maturity_date END)::date AS maturity_date,
        (CASE WHEN s.security_id IS NOT NULL THEN s.contract_month ELSE d.contract_month END)::varchar AS contract_month,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.p1_name END)::varchar AS p1_name,
        (CASE WHEN v_keep_p2_name THEN (CASE WHEN iv.security_id IS NOT NULL THEN iv.p2_name END)::varchar
              ELSE replace(replace((CASE WHEN iv.security_id IS NOT NULL THEN iv.p2_name END)::varchar, 'GBB', 'GBP'), 'ERR', 'EUR') END)::varchar AS p2_name,   -- v13 (was postprocess)
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.p1_settleprice END)::double precision AS p1_settleprice,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.p2_settleprice END)::double precision AS p2_settleprice,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.strike ELSE CASE WHEN s.security_id IS NOT NULL THEN s.strike ELSE d.strike END END)::double precision AS strike,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.barrier1_level ELSE CASE WHEN s.security_id IS NOT NULL THEN s.barrier1_level END END)::double precision AS barrier1_level,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.vol1_id ELSE CASE WHEN s.security_id IS NOT NULL THEN s.vol1_id END END)::varchar AS vol1_id,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.vol2_id ELSE CASE WHEN s.security_id IS NOT NULL THEN s.vol2_id END END)::varchar AS vol2_id,
        (cv.p1_vol)::double precision AS p1_vol,
        (cv.p2_vol)::double precision AS p2_vol,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.correl_12 END)::double precision AS correl_12,
        (CASE WHEN d.isbarrier1_breached THEN 1 ELSE 0 END)::integer AS barrier1_hit,
        (d.deal_status)::varchar AS deal_status,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.market_action ELSE d.market_action END)::varchar AS market_action,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.original_lots ELSE d.original_lots END)::double precision AS original_lots,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.active_lots ELSE d.active_lots END)::double precision AS active_lots,
        (CASE WHEN a.security_id IS NOT NULL THEN a.lot_mult1 END)::double precision AS lot_mult1,
        (CASE WHEN a.security_id IS NOT NULL THEN a.curr_mult1 END)::double precision AS curr_mult1,
        (CASE WHEN a.security_id IS NOT NULL THEN a.mult_factor END)::double precision AS mult_factor,
        (CASE WHEN a.security_id IS NOT NULL THEN a.nc_factor END)::double precision AS nc_factor,
        (fx.fx_nc_factor)::double precision AS fx_nc_factor,
        (a.invenio_product_code)::varchar AS invenio_product_code,
        (a.product_name)::varchar AS product_name,
        (a.exchange_name)::varchar AS exchange_name,
        (vfx.view_fx_nc_factor)::double precision AS view_fx_nc_factor,
        (vfx.view_actual_fx_nc_factor)::double precision AS view_actual_fx_nc_factor,
        (10)::smallint AS builder_version,
        (iv.settlement_price)::double precision AS option_settlement_price,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.current_premium ELSE d.current_premium END)::double precision AS current_premium,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.original_premium ELSE d.original_premium END)::double precision AS original_premium,
        (ep.settle_price)::double precision AS settle_price,
        (sv.settle_delta_1 * d.active_lots)::double precision AS settle_delta_1,
        (sv.settle_delta_2 * d.active_lots)::double precision AS settle_delta_2,
        (sv.settle_gamma_11 * d.active_lots * a.lot_mult1 / NULLIF(a.curr_mult1, 0))::double precision AS settle_gamma_11,
        (sv.settle_gamma_12 * d.active_lots * a.lot_mult1 / NULLIF(a.curr_mult1, 0))::double precision AS settle_gamma_12,
        (sv.settle_gamma_21 * d.active_lots * a.lot_mult1 / NULLIF(a.curr_mult1, 0))::double precision AS settle_gamma_21,
        (sv.settle_gamma_22 * d.active_lots * a.lot_mult1 / NULLIF(a.curr_mult1, 0))::double precision AS settle_gamma_22,
        (sv.settle_vega_1 * d.active_lots * a.mult_factor * a.nc_factor)::double precision AS settle_vega_1,
        (sv.settle_vega_2 * d.active_lots * a.mult_factor * a.nc_factor)::double precision AS settle_vega_2,
        (sv.settle_theta * d.active_lots * a.mult_factor * a.nc_factor)::double precision AS settle_theta,
        (sv.settle_chi * d.active_lots * a.mult_factor * a.nc_factor)::double precision AS settle_chi,
        (sv.settle_curr_exp * a.is_delta_curr_exp)::double precision AS settle_delta_curr_exp,
        (sv.settle_curr_exp * a.is_pnl_curr_exp)::double precision AS settle_pnl_curr_exp,
        (((ep.settle_price - d.current_premium) * d.active_lots * a.mult_factor * CASE WHEN (v_thick AND v_bu <> 'ORM') AND d.deal_status = 'Dead' AND COALESCE(raw.is_fixing_done, 0) = 1 THEN COALESCE(fx.fx_nc_factor, 1) ELSE a.nc_factor * COALESCE(fx.fx_nc_factor, 1) END) / CASE WHEN v_bu IN ('CFS','ORM','ROV') AND s.maturity_date > v_settlement_date AND (CASE WHEN raw.trade_id IS NOT NULL THEN raw.netting_status ELSE d.netting_status END) IN ('not_netted','partially_netted') AND COALESCE(tg.group_type::text, '') <> 'FXD' THEN COALESCE(NULLIF(fx.fx_nc_factor, 0), 1) ELSE 1 END)::double precision AS mtm_usd,
        ((ep.settle_price - d.current_premium) * d.active_lots * a.mult_factor)::double precision AS mtm_nc,
        (((ep.settle_price - d.original_premium) * d.active_lots * a.mult_factor * CASE WHEN v_thick AND COALESCE(raw.is_fixing_done, 0) = 1 AND (upper(trim(s.derivative_type)) IN ('CS_FUTURE','CS_VANILLA_CALL','CS_VANILLA_PUT') OR (d.deal_status = 'Dead' AND lower(trim(s.derivative_type)) = 'future' AND (CASE WHEN v_bu = 'ORM' THEN a.invenio_product_code = 'CM KO' ELSE a.invenio_product_code IN ('CM KO','CM RS') END))) THEN COALESCE(fx.fx_nc_factor, 1) WHEN v_thick AND d.deal_status = 'Live' AND COALESCE(raw.is_fixing_done, 0) = 1 AND lower(trim(s.derivative_type)) = 'future' THEN a.nc_factor ELSE a.nc_factor * COALESCE(fx.fx_nc_factor, 1) END) / CASE WHEN v_bu IN ('CFS','ORM','ROV') AND s.maturity_date > v_settlement_date AND (CASE WHEN raw.trade_id IS NOT NULL THEN raw.netting_status ELSE d.netting_status END) IN ('not_netted','partially_netted') AND COALESCE(tg.group_type::text, '') <> 'FXD' THEN COALESCE(NULLIF(fx.fx_nc_factor, 0), 1) ELSE 1 END)::double precision AS cumulative_mtm_usd,
        ((ep.settle_price - d.original_premium) * d.active_lots * a.mult_factor)::double precision AS cumulative_mtm_nc,
        (CASE WHEN d.deal_status = 'Dead' THEN (ep.settle_price - d.current_premium) * d.active_lots * a.mult_factor * CASE WHEN (v_thick AND v_bu <> 'ORM') AND COALESCE(raw.is_fixing_done, 0) = 1 THEN COALESCE(fx.fx_nc_factor, 1) ELSE a.nc_factor * COALESCE(fx.fx_nc_factor, 1) END ELSE 0 END)::double precision AS realised_mtm_usd,
        (CASE WHEN d.deal_status = 'Live' THEN (ep.settle_price - d.current_premium) * d.active_lots * a.mult_factor * a.nc_factor * COALESCE(fx.fx_nc_factor, 1) ELSE 0 END)::double precision AS unrealised_mtm_usd,
        (CASE WHEN d.deal_status = 'Dead' THEN (ep.settle_price - d.current_premium) * d.active_lots * a.mult_factor ELSE 0 END)::double precision AS realised_mtm_nc,
        (CASE WHEN d.deal_status = 'Live' THEN (ep.settle_price - d.current_premium) * d.active_lots * a.mult_factor ELSE 0 END)::double precision AS unrealised_mtm_nc,
        (d.original_lots * d.original_premium * a.mult_factor)::double precision AS premium_paid,
        (d.active_lots * ep.settle_price * a.mult_factor)::double precision AS market_value,
        (NULL)::double precision AS realised_cash_balance,
        (NULL)::double precision AS unrealised_cash_balance,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.execution_broker ELSE d.execution_broker END)::varchar AS execution_broker,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.clearing_broker ELSE d.clearing_broker END)::varchar AS clearing_broker,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.exe_type ELSE d.exe_type END)::varchar AS exe_type,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.brokerage_rate_type ELSE d.brokerage_rate_type END)::varchar AS brokerage_rate_type,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.spcl_rate ELSE d.spcl_rate END)::double precision AS spcl_rate,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.opt_periodicity ELSE d.opt_periodicity END)::varchar AS opt_periodicity,
        (d.subcontract_number)::varchar AS subcontract_number,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.netting_status ELSE d.netting_status END)::varchar AS netting_status,
        (d.netting_id)::varchar AS netting_id,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.netted_lots ELSE d.netted_lots END)::double precision AS netted_lots,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.trade_source ELSE d.trade_source END)::varchar AS trade_source,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.comment END)::varchar AS comment,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.strategy END)::varchar AS strategy,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.leg_1 END)::varchar AS leg_1,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.price_1 END)::double precision AS price_1,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.leg_2 END)::varchar AS leg_2,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.price_2 END)::double precision AS price_2,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.reference END)::varchar AS reference,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.port END)::varchar AS port,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.premium_1 END)::double precision AS premium_1,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.trade_category ELSE d.trade_category END)::varchar AS trade_category,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.trader_name ELSE d.trader_name END)::varchar AS trader_name,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.fixing_date ELSE CASE WHEN raw.trade_id IS NOT NULL THEN raw.fixing_date ELSE d.fixing_date END END)::date AS fixing_date,
        (f.fixing_rate)::double precision AS fixing_rate,
        (st.structure_name)::varchar AS structure_name,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.prd_category END)::varchar AS prd_category,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.sw_id END)::varchar AS sw_id,
        (CASE WHEN raw.trade_id IS NOT NULL THEN raw.is_fixing_done END)::integer AS is_fixing_done,
        (NULL)::double precision AS mtm_cny,
        (NULL)::double precision AS cumulative_mtm_cny,
        (NULL)::double precision AS realised_mtm_cny,
        (NULL)::double precision AS unrealised_mtm_cny,
        (ca.corporate_action_type)::varchar AS corporate_action_type,
        (ca.corporate_action_id)::varchar AS corporate_action_id,
        (ca.corporate_action_valuation_date)::date AS corporate_action_valuation_date,
        (ca.corporate_action_execution_date)::date AS corporate_action_execution_date,
        (ca.corporate_action_value)::double precision AS corporate_action_value,
        (ca.corporate_action_withholding_tax)::double precision AS corporate_action_withholding_tax,
        (NULL)::double precision AS new_current_premium,
        (NULL)::varchar AS new_trade_id,
        (NULL)::varchar AS h_p,
        (v_run.requested_by)::varchar AS created_by,
        (v_run.requested_by)::varchar AS updated_by,
        (current_timestamp)::timestamp without time zone AS created_timestamp,
        (current_timestamp)::timestamp without time zone AS updated_timestamp
    FROM pg_temp.rb_deal d
    JOIN pg_temp.rb_fy raw
      ON raw.trade_id = d.trade_id
    LEFT JOIN cloned_security_info_table s
      ON s.tenant_id = v_tenant
     AND s.business_unit = v_bu
     AND s.security_id = d.security_id
    LEFT JOIN pg_temp.rb_pricing a
      ON a.security_id = d.security_id
    LEFT JOIN pg_temp.rb_siv iv
      ON iv.security_id = d.security_id
    LEFT JOIN pg_temp.rb_sv sv
      ON sv.security_id = d.security_id
    LEFT JOIN pg_temp.rb_scv cv
      ON cv.security_id = d.security_id
    LEFT JOIN pg_temp.rb_fp fp
      ON fp.security_id = s.security_id
    LEFT JOIN pg_temp.rb_fpx fpx
      ON fpx.security_id = s.security_id
    LEFT JOIN LATERAL (
        SELECT CASE WHEN s.derivative_type IN ('future','index_swap') AND v_date > s.maturity_date
                    THEN COALESCE(fp.last_price, sv.settle_price)
                    WHEN v_date > s.maturity_date
                         AND ((lower(s.derivative_type) IN ('fx_vanilla_call','fx_vanilla_put') AND v_bu IN ('CFS','CTO','ORM','OSG','RMC','ROV'))
                           OR (lower(s.derivative_type) IN ('fx_amer_down_in_call','fx_amer_down_in_put','fx_amer_down_out_call','fx_amer_down_out_put','fx_amer_up_in_call','fx_amer_up_in_put','fx_amer_up_out_call','fx_amer_up_out_put') AND v_bu IN ('CFS','ORM')))
                    THEN fpx.last_price
                    ELSE sv.settle_price END AS settle_price
    ) ep ON true
    LEFT JOIN pg_temp.rb_group tg
      ON tg.security_id = d.security_id
    LEFT JOIN pg_temp.rb_fx fx
      ON fx.trade_id = d.trade_id
    LEFT JOIN pg_temp.rb_vfx vfx
      ON vfx.trade_id = d.trade_id
    LEFT JOIN pg_temp.rb_fixing f
      ON f.trade_id = d.trade_id
    LEFT JOIN pg_temp.rb_structure st
      ON st.contract_number = d.contract_number
    LEFT JOIN pg_temp.rb_ca ca
      ON ca.trade_id = d.trade_id
    LEFT JOIN derivative_type_table dt
      ON dt.tenant_id = v_tenant
     AND lower(dt.derivative_type) = lower(CASE WHEN s.security_id IS NOT NULL
                                                  THEN s.derivative_type ELSE d.derivative_type END)
     AND lower(dt.status) = 'active';

    GET DIAGNOSTICS v_count = ROW_COUNT;
    RAISE NOTICE 'recon_settle % insert: % ms, total % ms, rows %', p_run_id,
        round(extract(epoch FROM clock_timestamp() - v_t) * 1000),
        round(extract(epoch FROM clock_timestamp() - v_t0) * 1000), v_count;
    -- v13: keep the step times with the run (same transaction: kept only if the refresh commits)
    v_timings := v_timings || jsonb_build_object('insert', round(extract(epoch FROM clock_timestamp() - v_t) * 1000),
                                                 'materialise_total', round(extract(epoch FROM clock_timestamp() - v_t0) * 1000),
                                                 'rows', v_count);
    UPDATE recon_refresh_run SET stage_timings = COALESCE(stage_timings, '{}'::jsonb) || v_timings WHERE uuid = p_run_id;
    PERFORM set_config('application_name', left('recon ' || p_run_id::text || ' postprocess', 63), true);
    RETURN v_count;
END;
$function$;


-- TZT (OGP): lot_mult1 / mult_factor come from extract_mult_factor_table (hours per month, +24 Feb of years 28/32/36/40),
-- same rule as helper_settle_pricing_and_traders_pricing_view (tzt-v2). All other products/BUs unchanged (pm1 values).
-- A TZT id without a valid month letter gives NULL, as in that view, not the product master 744.
-- recon_materialize_traders v7 = v6 + the DELETE of the run's old rows filters on tenant_id, business_unit, settlement_date and run_id (10 Dec 2026, speed step 2),
--  so it uses index ix_recon_traders_published (tenant_id, business_unit, settlement_date, run_id) instead of scanning recon_traders_snapshot. The values are the ones
--  this function writes on every row (v_tenant, v_bu, v_settlement_date), so the same rows are deleted. Nothing else changes.
-- recon_materialize_traders v6 = v5 + instrument_class and instrument_family from derivative_type_table (tenant, lower(derivative_type), status active),
--  ported from Pramod's branch fix/recon-instrument-classification (521645b, same text). Nothing else changes. Rule recon-instr-01: no duplicate active types.
-- recon_materialize_traders v5 = v4 with stage 7 (rb_fx) corrected to MATLAB: BU-aware product code (fn_recon_invenio_product_code),
-- the full fx_nc_factor_view rules (fn_recon_fx_nc_factor_value) and case-insensitive rate lookups. Nothing else changed.
-- recon_materialize_traders_v4 = previous version + source_trade_id (trade id as in the live deal tables, without the business-unit suffix).
-- recon_materialize_traders
-- Source of truth: D:/oga/analysis/recon-generic-2026-10-06/04_recon_materializers_staged_original_names.sql (2026-10-07 08:12),
-- the staged materializer under the original name; prod runs the same logic (verified 2026-10-12, only logging style differs).
-- To change this function edit this file and raise the id of the one changeset that runs it (the _vN in the file name is not the changeset version).
CREATE OR REPLACE FUNCTION recon_materialize_traders(p_run_id uuid)
RETURNS bigint
LANGUAGE plpgsql
SET search_path FROM CURRENT
SET work_mem = '256MB'
SET plan_cache_mode = 'force_custom_plan'
SET jit = off
SET enable_nestloop = off
AS $function$
DECLARE
    v_run              recon_refresh_run%ROWTYPE;
    v_tenant           varchar;
    v_bu               varchar;
    v_date             date;
    v_settlement_date  date;
    v_vdt_max          date;
    v_count            bigint;
    v_t0               timestamptz := clock_timestamp();
    v_t                timestamptz := clock_timestamp();
BEGIN
    SELECT * INTO STRICT v_run
    FROM recon_refresh_run
    WHERE uuid = p_run_id
      AND view_type = 'TRADERS_PRICING';

    v_tenant          := v_run.tenant_id;
    v_bu              := upper(trim(v_run.business_unit));
    v_date            := v_run.resolved_value_date;
    v_settlement_date := v_run.resolved_settlement_date;

    -- BU's current valuation date (helper_barrier_monitoring_view cut-off)
    SELECT MAX(vdt.value_date) INTO v_vdt_max
    FROM valuation_date_table vdt
    WHERE vdt.tenant_id = v_tenant
      AND vdt.business_unit = v_bu;

    IF to_regclass('pg_temp.rb_fy') IS NOT NULL THEN DROP TABLE pg_temp.rb_fy; END IF;

    CREATE TEMP TABLE rb_fy ON COMMIT DROP AS
    WITH fx_fix AS (
        -- one fixing row per trade (latest), only used for the 5 fixing BUs
        SELECT DISTINCT ON (f.trade_id)
               f.trade_id, f.fixing_date, f.fixing_rate
        FROM fixing_table f
        WHERE f.tenant_id = v_tenant
          AND f.business_unit = v_bu
          AND v_bu IN ('OG2','OGP','RBA','RBC','USG')
        ORDER BY f.trade_id, f.fixing_date DESC NULLS LAST
    )
    SELECT
        cdt.trade_id,
        cdt.security_id,
        cdt.portfolio,
        cdt.subportfolio,
        cdt.parent_trade_id,
        cdt.transaction_date,
        cdt.market_action,
        cdt.original_lots,
        cdt.premium            AS original_premium,
        vfy.financial_year,
        pft.premium            AS current_premium,
        l.active_lots,
        cdt.counterparty_parent,
        cdt.contract_number,
        cdt.instrument,
        cdt.opt_periodicity,
        cdt.execution_broker,
        cdt.clearing_broker,
        cdt.exe_type,
        cdt.brokerage_rate_type,
        cdt.spcl_rate,
        CASE WHEN v_bu IN ('OG2','OGP','RBA','RBC','USG')
             THEN fx.fixing_date ELSE cdt.fixing_date END AS fixing_date,
        cdt.is_fixing_done,
        cdt.trade_source,
        cdt.trade_category,
        cdt.trader_name,
        cdt.deal_status        AS ticket_deal_status,   -- deal ticket's own Live/Dead
        cdt.reset_status,
        cdt.reset_date,
        cdt.netting_status,
        cdt.netting_date,
        cdt.netted_lots,
        cdt.subcontract_number,
        cdt.netting_id
    FROM latest_active_lot l
    JOIN cloned_deal_ticket_table cdt
      ON cdt.tenant_id = l.tenant_id
     AND cdt.business_unit = l.business_unit
     AND cdt.trade_id = l.trade_id
     AND cdt.is_latest_version = 1
    JOIN valuation_financial_year_view vfy
      ON vfy.tenant_id = l.tenant_id
     AND vfy.business_unit = l.business_unit
    JOIN premium_fy_table pft
      ON pft.tenant_id = l.tenant_id
     AND pft.business_unit = l.business_unit
     AND pft.trade_id = l.trade_id
     AND pft.financial_year = vfy.financial_year
    LEFT JOIN fx_fix fx
      ON fx.trade_id = l.trade_id
    WHERE l.tenant_id = v_tenant
      AND l.business_unit = v_bu
      AND cdt.transaction_date < v_date
      AND (   v_bu NOT IN ('ALM','BKR','EBO','GPC','OAD','ODR','OG2','OGP','SPC','STG','TSY','USG')
           OR lower(cdt.subportfolio) NOT LIKE 'conso%');

    ANALYZE pg_temp.rb_fy;
        RAISE NOTICE 'recon_traders % rb_fy: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();


    -- =====================================================================
    -- STAGE 2: rb_barrier  - 1 row per security
    -- helper_barrier_monitoring_view semantics: every monitoring row up to
    -- the BU's (current) valuation date, MAX of the breach flags.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_barrier') IS NOT NULL THEN DROP TABLE pg_temp.rb_barrier; END IF;

    CREATE TEMP TABLE rb_barrier ON COMMIT DROP AS
    SELECT bmt.security_id,
           MAX(bmt.isbarrier1_breached) AS isbarrier1_breached,
           MAX(bmt.isbarrier2_breached) AS isbarrier2_breached
    FROM barrier_monitoring_table bmt
    WHERE bmt.tenant_id = v_tenant
      AND bmt.business_unit = v_bu
      AND bmt.value_date <= v_vdt_max
      AND bmt.security_id IN (SELECT f.security_id FROM pg_temp.rb_fy f)
    GROUP BY bmt.security_id;

    ANALYZE pg_temp.rb_barrier;
        RAISE NOTICE 'recon_traders % rb_barrier: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();


    -- =====================================================================
    -- STAGE 3: rb_deal  - 1 row per trade
    -- Same columns, CASE and WHERE as recon_deal_status_source,
    -- incl. the reset rule (PF6 PF9 QF1 QF2 RBA RBC RBH). Title case.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_deal') IS NOT NULL THEN DROP TABLE pg_temp.rb_deal; END IF;

    CREATE TEMP TABLE rb_deal ON COMMIT DROP AS
    SELECT
        d.portfolio::text            AS portfolio,
        d.subportfolio::text         AS subportfolio,
        d.parent_trade_id::text      AS parent_trade_id,
        d.trade_id::text             AS trade_id,
        d.transaction_date::date     AS transaction_date,
        d.security_id::text          AS security_id,
        d.market_action::text        AS market_action,
        d.original_lots::numeric     AS original_lots,
        d.original_premium::numeric  AS original_premium,
        d.financial_year::text       AS financial_year,
        d.current_premium::numeric   AS current_premium,
        d.active_lots::numeric       AS active_lots,
        d.counterparty_parent::text  AS counterparty_parent,
        d.contract_number::text      AS contract_number,
        d.instrument::text           AS instrument,
        d.opt_periodicity::text      AS opt_periodicity,
        s.maturity_date::date        AS maturity_date,
        s.derivative_type::text      AS derivative_type,
        s.contract_month::text       AS contract_month,
        s.strike::numeric            AS strike,
        s.barrier1_level::numeric    AS barrier_level,
        (COALESCE(b.isbarrier1_breached, 0) <> 0) AS isbarrier1_breached,
        v_date            AS value_date,
        s.settlement_source::text    AS settlement_source,
        CASE
            WHEN s.maturity_date < v_date
              OR (v_bu IN ('PF6','PF9','QF1','QF2','RBA','RBC','RBH')
                  AND d.reset_status IS NOT NULL AND d.reset_date <= v_date)
              OR (d.netting_status = 'fully_netted' AND d.netting_date <= v_date)
              OR (s.derivative_type ILIKE '%out%' AND COALESCE(b.isbarrier1_breached, 0) <> 0)
            THEN 'Dead' ELSE 'Live'
        END                          AS deal_status,
        d.execution_broker::text     AS execution_broker,
        d.clearing_broker::text      AS clearing_broker,
        d.exe_type::text             AS exe_type,
        d.brokerage_rate_type::text  AS brokerage_rate_type,
        d.spcl_rate::numeric         AS spcl_rate,
        d.subcontract_number::text   AS subcontract_number,
        d.netting_status::text       AS netting_status,
        d.netting_id::text           AS netting_id,
        d.netted_lots::numeric       AS netted_lots,
        d.fixing_date::date          AS fixing_date,
        d.trade_source::text         AS trade_source,
        d.trade_category::text       AS trade_category,
        d.trader_name::text          AS trader_name,
        -- extra columns for later stages (not in recon_deal_status_source)
        d.is_fixing_done,
        d.ticket_deal_status::text   AS ticket_deal_status
    FROM pg_temp.rb_fy d
    LEFT JOIN cloned_security_info_table s
      ON s.tenant_id = v_tenant
     AND s.business_unit = v_bu
     AND s.security_id = d.security_id
    LEFT JOIN pg_temp.rb_barrier b
      ON b.security_id = d.security_id
    WHERE
          s.maturity_date < v_date
       OR (v_bu IN ('PF6','PF9','QF1','QF2','RBA','RBC','RBH')
           AND d.reset_status IS NOT NULL AND d.reset_date <= v_date)
       OR (d.netting_status = 'fully_netted' AND d.netting_date <= v_date)
       OR (s.derivative_type ILIKE '%out%' AND COALESCE(b.isbarrier1_breached, 0) <> 0)
       OR (
            (v_bu NOT IN ('PF6','PF9','QF1','QF2','RBA','RBC','RBH')
             OR d.reset_status IS NULL OR d.reset_date > v_date)
            AND (
                 s.maturity_date IS NULL
              OR (d.netting_status = 'fully_netted' AND d.netting_date > v_date)
              OR (v_date <= s.maturity_date
                  AND d.netting_status IN ('not_netted','partially_netted')
                  AND (s.derivative_type NOT ILIKE '%out%'
                       OR COALESCE(b.isbarrier1_breached, 0) = 0))
            )
       );

    ANALYZE pg_temp.rb_deal;
        RAISE NOTICE 'recon_traders % rb_deal: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();


    -- =====================================================================
    -- STAGE 4: run securities and (security, subportfolio) keys
    -- Everything after this point is computed only for these.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_sec') IS NOT NULL THEN DROP TABLE pg_temp.rb_sec; END IF;
    CREATE TEMP TABLE rb_sec ON COMMIT DROP AS
    SELECT DISTINCT d.security_id
    FROM pg_temp.rb_deal d
    WHERE d.security_id IS NOT NULL;
    ANALYZE pg_temp.rb_sec;
        RAISE NOTICE 'recon_traders % rb_sec: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();

    IF to_regclass('pg_temp.rb_key') IS NOT NULL THEN DROP TABLE pg_temp.rb_key; END IF;
    CREATE TEMP TABLE rb_key ON COMMIT DROP AS
    SELECT DISTINCT d.security_id, d.subportfolio
    FROM pg_temp.rb_deal d
    WHERE d.security_id IS NOT NULL
      AND d.subportfolio IS NOT NULL;
    ANALYZE pg_temp.rb_key;
        RAISE NOTICE 'recon_traders % rb_key: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();


    -- =====================================================================
    -- STAGE 5: rb_group - trade group per security (unchanged logic)
    -- =====================================================================
    IF to_regclass('pg_temp.rb_group') IS NOT NULL THEN DROP TABLE pg_temp.rb_group; END IF;
    CREATE TEMP TABLE rb_group ON COMMIT DROP AS
    SELECT DISTINCT d.security_id, d.derivative_type,
        CASE
            WHEN d.derivative_type ILIKE 'vanilla%' AND d.settlement_source = 'otc' THEN 'OTC'
            WHEN d.derivative_type ILIKE 'vanilla%' AND d.settlement_source = 'exchange_traded' THEN 'OFUT'
            ELSE t.group_type::text
        END AS group_type
    FROM pg_temp.rb_deal d
    LEFT JOIN derivative_type_table t
      ON t.tenant_id = v_tenant
     AND t.derivative_type = d.derivative_type;
    ANALYZE pg_temp.rb_group;
        RAISE NOTICE 'recon_traders % rb_group: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();


    -- =====================================================================
    -- STAGE 6: rb_pricing - recon_pricing_attributes_source logic,
    -- run securities only. p_actual: TRADERS/SETTLE = false, ACTUAL = true.
    -- Same 21-column DISTINCT as the original.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_cm') IS NOT NULL THEN DROP TABLE pg_temp.rb_cm; END IF;
    CREATE TEMP TABLE rb_cm ON COMMIT DROP AS
    SELECT *
    FROM recon_currency_multiplier_source(
            v_tenant, v_date, false);
    ANALYZE pg_temp.rb_cm;
        RAISE NOTICE 'recon_traders % rb_cm: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();

    IF to_regclass('pg_temp.rb_pricing') IS NOT NULL THEN DROP TABLE pg_temp.rb_pricing; END IF;
    CREATE TEMP TABLE rb_pricing ON COMMIT DROP AS
    SELECT DISTINCT
        s.security_id::text            AS security_id,
        u1.underlying_id::text         AS underlying1_id,
        u2.underlying_id::text         AS underlying2_id,
        pm1.bbg_product_code::text     AS product_code1,
        u2.invenio_product_code::text  AS product_code2,
        cm1.curr_mult                  AS curr_mult1,
        cm2.curr_mult                  AS curr_mult2,
        CASE WHEN v_bu = 'OGP' AND pm1.bbg_product_code = 'TZT' THEN
              em.lot_mult::numeric + CASE WHEN em.month_label = 'G' AND right(rtrim(s.underlying1_id), 2) IN ('28','32','36','40') THEN 24 ELSE 0 END
             ELSE pm1.lot_mult::numeric END::numeric AS lot_mult1,
        pm2.lot_mult::numeric          AS lot_mult2,
        cm1.nc_factor                  AS nc_factor1,
        cm2.nc_factor                  AS nc_factor2,
        pm1.is_delta_curr_exp::numeric AS is_delta_curr_exp,
        pm1.is_pnl_curr_exp::numeric   AS is_pnl_curr_exp,
        CASE WHEN v_bu = 'OGP' AND pm1.bbg_product_code = 'TZT' THEN
              em.mult_factor::numeric + CASE WHEN em.month_label = 'G' AND right(rtrim(s.underlying1_id), 2) IN ('28','32','36','40') THEN 24 ELSE 0 END
             ELSE pm1.murex_mult::numeric END::numeric AS mult_factor,
        cm1.murex_nc_factor            AS nc_factor,
        pm1.product_name::text         AS product_name,
        pm1.price_conv_factor::numeric AS conv_factor,
        pm1.asset_class::text          AS asset_class,
        pm1.curr_mult_type::text       AS curr_mult_type,
        pm1.invenio_product_code::text AS invenio_product_code,
        pm1.exchange_name::text        AS exchange_name
    FROM cloned_security_info_table s
    JOIN pg_temp.rb_sec r
      ON r.security_id = s.security_id
    LEFT JOIN underlying_list_table u1
      ON u1.tenant_id = v_tenant AND u1.underlying_id = s.underlying1_id
    LEFT JOIN underlying_list_table u2
      ON u2.tenant_id = v_tenant AND u2.underlying_id = s.underlying2_id
    LEFT JOIN product_master_table pm1
      ON pm1.tenant_id = v_tenant AND pm1.invenio_product_code = s.product_code
    LEFT JOIN extract_mult_factor_table em
      ON v_bu = 'OGP' AND pm1.bbg_product_code = 'TZT'
     AND em.month_label = upper(left(substring(s.underlying1_id FROM '(\S+)\s*$'), 1))
    LEFT JOIN product_master_table pm2
      ON pm2.tenant_id = v_tenant AND pm2.invenio_product_code = u2.invenio_product_code
    LEFT JOIN pg_temp.rb_cm cm1
      ON cm1.invenio_product_code = s.product_code
    LEFT JOIN pg_temp.rb_cm cm2
      ON cm2.invenio_product_code = u2.invenio_product_code
    WHERE s.tenant_id = v_tenant
      AND s.business_unit = v_bu;
    ANALYZE pg_temp.rb_pricing;
        RAISE NOTICE 'recon_traders % rb_pricing: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();


    -- =====================================================================
    -- STAGE 7: rb_fx - recon_fx_nc_factor_source logic, run trades only.
    -- Same eligible-deal join (all versions of the trade), CASE, DISTINCT.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_fx') IS NOT NULL THEN DROP TABLE pg_temp.rb_fx; END IF;
    CREATE TEMP TABLE rb_fx ON COMMIT DROP AS
    WITH eligible_deal AS MATERIALIZED (
        SELECT d.trade_id, d.is_fixing_done, d.security_id, s.underlying1_id, s.currency,
               s.derivative_type, s.product_code
        FROM cloned_deal_ticket_table d
        JOIN cloned_security_info_table s
          ON s.tenant_id = d.tenant_id
         AND s.business_unit = d.business_unit
         AND s.security_id = d.security_id
        WHERE d.tenant_id = v_tenant
          AND d.business_unit = v_bu
          AND d.trade_id IN (SELECT x.trade_id FROM pg_temp.rb_deal x)
    ),
    -- the day's rates keyed on upper(underlying_id): MySQL matched underlying_id case-insensitively
    day_rates AS MATERIALIZED (
        SELECT DISTINCT ON (upper(x.underlying_id))
               upper(x.underlying_id) AS uid, x.settle_value
        FROM underlying_settle_value_table x
        WHERE x.tenant_id = v_tenant
          AND x.value_date = v_date
        ORDER BY upper(x.underlying_id), x.underlying_id
    )
    SELECT DISTINCT
        d.trade_id::text AS trade_id,
        fn_recon_fx_nc_factor_value(
            v_bu, d.derivative_type, d.product_code, pm.curr_mult_type, d.is_fixing_done::numeric,
            pm.constant_nc_factor::numeric, pm.constant_curr_mult::numeric, f.fixing_rate::numeric,
            conversion.settle_value::numeric, underlying.settle_value::numeric)::numeric AS fx_nc_factor
    FROM eligible_deal d
    LEFT JOIN underlying_list_table ul
      ON ul.tenant_id = v_tenant AND ul.underlying_id = d.underlying1_id
    LEFT JOIN product_master_table pm
      ON pm.tenant_id = v_tenant
     AND pm.invenio_product_code = fn_recon_invenio_product_code(
            v_bu, ul.underlying_id, ul.invenio_product_code, d.derivative_type, d.security_id, d.currency)
    LEFT JOIN fixing_table f
      ON f.tenant_id = v_tenant
     AND f.business_unit = v_bu
     AND f.trade_id = d.trade_id
    LEFT JOIN day_rates conversion
      ON conversion.uid = upper(pm.curr_mult_factor)
    LEFT JOIN day_rates underlying
      ON underlying.uid = upper(d.underlying1_id);
    ANALYZE pg_temp.rb_fx;
        RAISE NOTICE 'recon_traders % rb_fx: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();


    -- =====================================================================
    -- STAGE 8a: rb_live_key - (security, subportfolio) keys that
    -- helper_traders_security_info_view would return as Live / latest.
    --   CFS CTO ORM OSG RMC ROV  -> FY deals (= rb_fy, same date filter)
    --   BKR EBO GPC GRN OG2 OGP RBA RBC STG TSY USG -> cloned_deal_ticket_table
    --   any other BU             -> no rows (view has no branch for it)
    -- Only keys used by this run's deals (rb_key) are checked.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_live_key') IS NOT NULL THEN DROP TABLE pg_temp.rb_live_key; END IF;
    CREATE TEMP TABLE rb_live_key ON COMMIT DROP AS
    SELECT k.security_id, k.subportfolio
    FROM pg_temp.rb_key k
    WHERE v_bu IN ('CFS','CTO','ORM','OSG','RMC','ROV')
      AND EXISTS (SELECT 1 FROM pg_temp.rb_fy f
                  WHERE f.security_id = k.security_id
                    AND f.subportfolio = k.subportfolio
                    AND f.ticket_deal_status = 'Live')
    UNION ALL
    SELECT k.security_id, k.subportfolio
    FROM pg_temp.rb_key k
    WHERE v_bu IN ('BKR','EBO','GPC','GRN','OG2','OGP','RBA','RBC','STG','TSY','USG')
      AND EXISTS (SELECT 1 FROM cloned_deal_ticket_table c
                  WHERE c.tenant_id = v_tenant
                    AND c.business_unit = v_bu
                    AND c.security_id = k.security_id
                    AND c.subportfolio = k.subportfolio
                    AND c.transaction_date < v_date
                    AND c.deal_status = 'Live'
                    AND (c.is_latest_version = 1 OR c.is_latest_version IS NULL));
    ANALYZE pg_temp.rb_live_key;
        RAISE NOTICE 'recon_traders % rb_live_key: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();


    -- =====================================================================
    -- STAGE 8b: rb_iv - input_security_traders_value_view logic for the
    -- live keys and the run date. Same columns, joins and DISTINCT.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_iv') IS NOT NULL THEN DROP TABLE pg_temp.rb_iv; END IF;
    CREATE TEMP TABLE rb_iv ON COMMIT DROP AS
    WITH h AS (
        SELECT
            lk.security_id, lk.subportfolio,
            v.value_date, v.settlement_date,
            csi.strike, csi.strike1, csi.strike2, csi.vol1_id, csi.vol2_id,
            csi.maturity_date, csi.derivative_type, csi.underlying1_id, csi.underlying2_id,
            pm.skew_step AS skew_step1, pm2.skew_step AS skew_step2, pm.tick_size,
            csi.quanto_type, csi.settlement_source, csi.barrier_type, csi.barrier_obs_type,
            csi.barrier1_level, csi.barrier1_obs_startdate, csi.barrier1_obs_enddate, csi.barrier1_rebate,
            b.isbarrier1_breached,
            csi.barrier2_level, csi.barrier2_obs_startdate, csi.barrier2_obs_enddate, csi.barrier2_rebate,
            b.isbarrier2_breached,
            csi.averaging_frequency, csi.averaging_startdate, csi.averaging_enddate, savg.average_till_now,
            csi.accumulation_frequency, csi.accumulation_startdate, csi.accumulation_enddate,
            csi.currency, sacc.accumulation_till_now
        FROM pg_temp.rb_live_key lk
        JOIN valuation_date_table v
          ON v.tenant_id = v_tenant
         AND v.business_unit = v_bu
         AND v.value_date = v_date
        JOIN cloned_security_info_table csi          -- view requires status 'Active'
          ON csi.tenant_id = v_tenant
         AND csi.business_unit = v_bu
         AND csi.security_id = lk.security_id
         AND csi.status = 'Active'
        LEFT JOIN pg_temp.rb_barrier b
          ON b.security_id = csi.security_id
        LEFT JOIN security_accumulation_till_now_monitoring_table sacc
          ON sacc.tenant_id = csi.tenant_id AND sacc.business_unit = csi.business_unit
         AND sacc.security_id = csi.security_id AND sacc.value_date = v.value_date
        LEFT JOIN security_average_till_now_monitoring_table savg
          ON savg.tenant_id = csi.tenant_id AND savg.business_unit = csi.business_unit
         AND savg.security_id = csi.security_id AND savg.value_date = v.value_date
        LEFT JOIN underlying_list_table ul
          ON ul.tenant_id = csi.tenant_id AND ul.underlying_id = csi.underlying1_id
        LEFT JOIN cloned_underlying_list_table cul
          ON cul.tenant_id = csi.tenant_id AND cul.underlying_id = csi.underlying2_id
        LEFT JOIN product_master_table pm
          ON pm.tenant_id = csi.tenant_id AND pm.invenio_product_code = ul.invenio_product_code
        LEFT JOIN product_master_table pm2
          ON pm2.tenant_id = csi.tenant_id AND pm2.invenio_product_code = cul.invenio_product_code
    )
    SELECT DISTINCT
        v_tenant AS tenant_id,
        v_bu                          AS business_unit,
        h.security_id, h.subportfolio, h.currency, h.value_date,
        h.maturity_date               AS maturity,
        h.derivative_type             AS opt_type,
        h.underlying1_id              AS p1_name,
        h.underlying2_id              AS p2_name,
        ut1.traders_value             AS p1_settleprice,
        cut2.traders_value            AS p2_settleprice,
        ut1.risk_free_rate            AS rf_rate1,
        cut2.risk_free_rate           AS rf_rate2,
        ut1.div_yield                 AS p1_div_yield,
        cut2.div_yield                AS p2_div_yield,
        h.strike,
        tvs.vol_surf_type,
        tvf1.traders_vol              AS p1_vol,
        ctvf2.traders_vol             AS p2_vol,
        h.vol1_id, h.vol2_id, h.strike1, h.strike2,
        tfl1.atm_vol                  AS atm1_vol,
        tfl1.call_skew                AS call1_skew,
        tfl1.put_skew                 AS put1_skew,
        h.skew_step1                  AS skew1_step,
        ctfl2.atm_vol                 AS atm2_vol,
        ctfl2.call_skew               AS call2_skew,
        ctfl2.put_skew                AS put2_skew,
        h.skew_step2                  AS skew2_step,
        tc.correlation                AS correl_12,
        h.tick_size, h.quanto_type, h.barrier_type, h.barrier_obs_type,
        h.barrier1_level,
        h.barrier1_obs_startdate      AS barrier1_obs_sd,
        h.barrier1_obs_enddate        AS barrier1_obs_ed,
        h.barrier1_rebate,
        h.isbarrier1_breached         AS isbarrier1breached,
        h.barrier2_level,
        h.barrier2_obs_startdate      AS barrier2_obs_sd,
        h.barrier2_obs_enddate        AS barrier2_obs_ed,
        h.barrier2_rebate,
        h.isbarrier2_breached         AS isbarrier2breached,
        h.averaging_frequency         AS avg_freq,
        h.averaging_startdate         AS avg_sd,
        h.averaging_enddate           AS avg_ed,
        h.average_till_now            AS avg_till_now,
        h.accumulation_frequency      AS accum_freq,
        h.accumulation_startdate      AS accum_sd,
        h.accumulation_enddate        AS accum_ed,
        h.accumulation_till_now       AS accum_till_now,
        h.settlement_source,
        h.settlement_date,
        fmd.fixing_date
    FROM h
    LEFT JOIN traders_vol_surf_selection tvs
      ON tvs.tenant_id = v_tenant AND tvs.business_unit = v_bu
     AND tvs.subportfolio = h.subportfolio
    LEFT JOIN traders_vol_surf_fixed_table tvf1
      ON tvf1.tenant_id = v_tenant AND tvf1.business_unit = v_bu AND tvf1.subportfolio = h.subportfolio
     AND tvf1.vol_id = h.vol1_id AND tvf1.strike = h.strike1 AND tvf1.value_date = h.value_date
    LEFT JOIN traders_vol_surf_float_table tfl1
      ON tfl1.tenant_id = v_tenant AND tfl1.business_unit = v_bu AND tfl1.subportfolio = h.subportfolio
     AND tfl1.option_id = h.vol1_id AND tfl1.value_date = h.value_date
    LEFT JOIN underlying_traders_value_table ut1
      ON ut1.tenant_id = v_tenant AND ut1.business_unit = v_bu
     AND ut1.underlying_id = h.underlying1_id AND ut1.subportfolio = h.subportfolio
     AND ut1.value_date = h.value_date
    LEFT JOIN cloned_traders_vol_surf_fixed_table ctvf2
      ON ctvf2.tenant_id = v_tenant AND ctvf2.business_unit = v_bu AND ctvf2.subportfolio = h.subportfolio
     AND ctvf2.vol_id = h.vol2_id AND ctvf2.strike = h.strike2 AND ctvf2.value_date = h.value_date
    LEFT JOIN cloned_traders_vol_surf_float_table ctfl2
      ON ctfl2.tenant_id = v_tenant AND ctfl2.business_unit = v_bu AND ctfl2.subportfolio = h.subportfolio
     AND ctfl2.option_id = h.vol2_id AND ctfl2.value_date = h.value_date
    LEFT JOIN cloned_underlying_traders_value_table cut2
      ON cut2.tenant_id = v_tenant AND cut2.business_unit = v_bu
     AND cut2.underlying_id = h.underlying2_id AND cut2.subportfolio = h.subportfolio
     AND cut2.value_date = h.value_date
    LEFT JOIN traders_correl_surf_table tc
      ON tc.tenant_id = v_tenant AND tc.business_unit = v_bu AND tc.subportfolio = h.subportfolio
     AND tc.vol_id_1 = h.vol1_id AND tc.vol_id_2 = h.vol2_id AND tc.strike = h.strike
     AND tc.value_date = h.value_date
    LEFT JOIN fxoption_maturity_date_table fmd
      ON fmd.tenant_id = v_tenant AND fmd.business_unit = v_bu
     AND fmd.security_id = h.security_id
     AND v_bu IN ('ALM','OAD','ODR','SPC');
    ANALYZE pg_temp.rb_iv;
        RAISE NOTICE 'recon_traders % rb_iv: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();


    -- =====================================================================
    -- STAGE 8c: traders values and vols for the run's keys
    -- =====================================================================
    IF to_regclass('pg_temp.rb_tv') IS NOT NULL THEN DROP TABLE pg_temp.rb_tv; END IF;
    CREATE TEMP TABLE rb_tv ON COMMIT DROP AS
    SELECT tv.*
    FROM security_traders_value_table tv
    JOIN pg_temp.rb_key k
      ON k.security_id = tv.security_id AND k.subportfolio = tv.subportfolio
    WHERE tv.tenant_id = v_tenant
      AND tv.business_unit = v_bu
      AND tv.value_date = v_date;
    ANALYZE pg_temp.rb_tv;
        RAISE NOTICE 'recon_traders % rb_tv: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();

    IF to_regclass('pg_temp.rb_cv') IS NOT NULL THEN DROP TABLE pg_temp.rb_cv; END IF;
    CREATE TEMP TABLE rb_cv ON COMMIT DROP AS
    SELECT cv.*
    FROM calculated_traders_vol_table cv
    JOIN pg_temp.rb_key k
      ON k.security_id = cv.security_id AND k.subportfolio = cv.subportfolio
    WHERE cv.tenant_id = v_tenant
      AND cv.business_unit = v_bu;
    ANALYZE pg_temp.rb_cv;
        RAISE NOTICE 'recon_traders % rb_cv: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();


    -- =====================================================================
    -- STAGE 9: final INSERT into recon_traders_snapshot
    -- Explicit columns replace to_jsonb(d)||s||iv||a||build_object and
    -- jsonb_populate_record. Per column, the source with the highest
    -- priority wins when its row exists:  computed > a > iv > s > d.
    -- Text is cast to plain varchar so the column length is still enforced
    -- by the INSERT (too long = error, as before; never silent truncation).
    -- =====================================================================
    DELETE FROM recon_traders_snapshot WHERE tenant_id = v_tenant AND business_unit = v_bu AND settlement_date = v_settlement_date AND run_id = p_run_id;

    INSERT INTO recon_traders_snapshot (
        uuid,
        run_id,
        tenant_id,
        business_unit,
        settlement_date,
        asset_class,
        group_type,
        trade_id,
        source_trade_id,
        parent_trade_id,
        instrument,
        portfolio,
        subportfolio,
        product_code,
        value_date,
        security_id,
        derivative_type,
        instrument_class,
        instrument_family,
        counterparty_parent,
        contract_number,
        currency,
        transaction_date,
        maturity_date,
        contract_month,
        p1_name,
        p2_name,
        p1_settleprice,
        p2_settleprice,
        strike,
        barrier1_level,
        vol_surf_type,
        vol1_id,
        vol2_id,
        p1_vol,
        p2_vol,
        correl_12,
        barrier1_hit,
        deal_status,
        market_action,
        original_lots,
        active_lots,
        lot_mult1,
        curr_mult1,
        mult_factor,
        current_premium,
        original_premium,
        traders_value,
        traders_delta_1,
        traders_delta_2,
        traders_gamma_11,
        traders_gamma_12,
        traders_gamma_21,
        traders_gamma_22,
        traders_vega_1,
        traders_vega_2,
        traders_theta,
        traders_chi,
        traders_delta_curr_exp,
        traders_pnl_curr_exp,
        bv_usd,
        bv_nc,
        cumulative_bv_usd,
        cumulative_bv_nc,
        realised_bv_usd,
        unrealised_bv_usd,
        realised_bv_nc,
        unrealised_bv_nc,
        execution_broker,
        clearing_broker,
        exe_type,
        brokerage_rate_type,
        spcl_rate,
        opt_periodicity,
        subcontract_number,
        netting_status,
        netting_id,
        netted_lots,
        created_by,
        updated_by,
        created_timestamp,
        updated_timestamp
    )
    SELECT
        (gen_random_uuid())::uuid AS uuid,
        (p_run_id)::uuid AS run_id,
        (v_tenant)::varchar AS tenant_id,
        (v_bu)::varchar AS business_unit,
        (v_settlement_date)::date AS settlement_date,
        (CASE WHEN a.security_id IS NOT NULL THEN a.asset_class END)::varchar AS asset_class,
        (tg.group_type)::varchar AS group_type,
        (d.trade_id)::varchar AS trade_id,
        (d.trade_id)::varchar AS source_trade_id,
        (d.parent_trade_id)::varchar AS parent_trade_id,
        (d.instrument)::varchar AS instrument,
        (d.portfolio)::varchar AS portfolio,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.subportfolio ELSE d.subportfolio END)::varchar AS subportfolio,
        (a.product_code1)::varchar AS product_code,
        (v_date)::date AS value_date,
        (CASE WHEN a.security_id IS NOT NULL THEN a.security_id ELSE CASE WHEN iv.security_id IS NOT NULL THEN iv.security_id ELSE CASE WHEN s.security_id IS NOT NULL THEN s.security_id ELSE d.security_id END END END)::varchar AS security_id,
        (CASE WHEN s.security_id IS NOT NULL THEN s.derivative_type ELSE d.derivative_type END)::varchar AS derivative_type,
        dt.instrument_class::varchar AS instrument_class,
        dt.instrument_family::varchar AS instrument_family,
        (d.counterparty_parent)::varchar AS counterparty_parent,
        (d.contract_number)::varchar AS contract_number,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.currency ELSE CASE WHEN s.security_id IS NOT NULL THEN s.currency END END)::varchar AS currency,
        (d.transaction_date)::date AS transaction_date,
        (CASE WHEN s.security_id IS NOT NULL THEN s.maturity_date ELSE d.maturity_date END)::date AS maturity_date,
        (CASE WHEN s.security_id IS NOT NULL THEN s.contract_month ELSE d.contract_month END)::varchar AS contract_month,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.p1_name END)::varchar AS p1_name,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.p2_name END)::varchar AS p2_name,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.p1_settleprice END)::double precision AS p1_settleprice,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.p2_settleprice END)::double precision AS p2_settleprice,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.strike ELSE CASE WHEN s.security_id IS NOT NULL THEN s.strike ELSE d.strike END END)::double precision AS strike,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.barrier1_level ELSE CASE WHEN s.security_id IS NOT NULL THEN s.barrier1_level END END)::double precision AS barrier1_level,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.vol_surf_type END)::varchar AS vol_surf_type,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.vol1_id ELSE CASE WHEN s.security_id IS NOT NULL THEN s.vol1_id END END)::varchar AS vol1_id,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.vol2_id ELSE CASE WHEN s.security_id IS NOT NULL THEN s.vol2_id END END)::varchar AS vol2_id,
        (cv.p1_vol)::double precision AS p1_vol,
        (cv.p2_vol)::double precision AS p2_vol,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.correl_12 END)::double precision AS correl_12,
        (CASE WHEN d.isbarrier1_breached THEN 1 ELSE 0 END)::integer AS barrier1_hit,
        (d.deal_status)::varchar AS deal_status,
        (d.market_action)::varchar AS market_action,
        (d.original_lots)::double precision AS original_lots,
        (d.active_lots)::double precision AS active_lots,
        (CASE WHEN a.security_id IS NOT NULL THEN a.lot_mult1 END)::double precision AS lot_mult1,
        (CASE WHEN a.security_id IS NOT NULL THEN a.curr_mult1 END)::double precision AS curr_mult1,
        (CASE WHEN a.security_id IS NOT NULL THEN a.mult_factor END)::double precision AS mult_factor,
        (d.current_premium)::double precision AS current_premium,
        (d.original_premium)::double precision AS original_premium,
        (tv.traders_price)::double precision AS traders_value,
        (tv.traders_delta_1 * d.active_lots)::double precision AS traders_delta_1,
        (tv.traders_delta_2 * d.active_lots)::double precision AS traders_delta_2,
        (tv.traders_gamma_11 * d.active_lots * a.lot_mult1 / NULLIF(a.curr_mult1, 0))::double precision AS traders_gamma_11,
        (tv.traders_gamma_12 * d.active_lots * a.lot_mult1 / NULLIF(a.curr_mult1, 0))::double precision AS traders_gamma_12,
        (tv.traders_gamma_21 * d.active_lots * a.lot_mult1 / NULLIF(a.curr_mult1, 0))::double precision AS traders_gamma_21,
        (tv.traders_gamma_22 * d.active_lots * a.lot_mult1 / NULLIF(a.curr_mult1, 0))::double precision AS traders_gamma_22,
        (tv.traders_vega_1 * d.active_lots * a.mult_factor * a.nc_factor)::double precision AS traders_vega_1,
        (tv.traders_vega_2 * d.active_lots * a.mult_factor * a.nc_factor)::double precision AS traders_vega_2,
        (tv.traders_theta * d.active_lots * a.mult_factor * a.nc_factor)::double precision AS traders_theta,
        (tv.traders_chi * d.active_lots * a.mult_factor * a.nc_factor)::double precision AS traders_chi,
        (tv.traders_curr_exp * a.is_delta_curr_exp)::double precision AS traders_delta_curr_exp,
        (tv.traders_curr_exp * a.is_pnl_curr_exp)::double precision AS traders_pnl_curr_exp,
        ((tv.traders_price - d.current_premium) * d.active_lots * a.mult_factor * a.nc_factor * COALESCE(fx.fx_nc_factor, 1))::double precision AS bv_usd,
        ((tv.traders_price - d.current_premium) * d.active_lots * a.mult_factor)::double precision AS bv_nc,
        ((tv.traders_price - d.original_premium) * d.active_lots * a.mult_factor * a.nc_factor * COALESCE(fx.fx_nc_factor, 1))::double precision AS cumulative_bv_usd,
        ((tv.traders_price - d.original_premium) * d.active_lots * a.mult_factor)::double precision AS cumulative_bv_nc,
        (CASE WHEN d.deal_status = 'Dead' THEN (tv.traders_price - d.current_premium) * d.active_lots * a.mult_factor * a.nc_factor * COALESCE(fx.fx_nc_factor, 1) ELSE 0 END)::double precision AS realised_bv_usd,
        (CASE WHEN d.deal_status = 'Live' THEN (tv.traders_price - d.current_premium) * d.active_lots * a.mult_factor * a.nc_factor * COALESCE(fx.fx_nc_factor, 1) ELSE 0 END)::double precision AS unrealised_bv_usd,
        (CASE WHEN d.deal_status = 'Dead' THEN (tv.traders_price - d.current_premium) * d.active_lots * a.mult_factor ELSE 0 END)::double precision AS realised_bv_nc,
        (CASE WHEN d.deal_status = 'Live' THEN (tv.traders_price - d.current_premium) * d.active_lots * a.mult_factor ELSE 0 END)::double precision AS unrealised_bv_nc,
        (d.execution_broker)::varchar AS execution_broker,
        (d.clearing_broker)::varchar AS clearing_broker,
        (d.exe_type)::varchar AS exe_type,
        (d.brokerage_rate_type)::varchar AS brokerage_rate_type,
        (d.spcl_rate)::double precision AS spcl_rate,
        (d.opt_periodicity)::varchar AS opt_periodicity,
        (d.subcontract_number)::varchar AS subcontract_number,
        (d.netting_status)::varchar AS netting_status,
        (d.netting_id)::varchar AS netting_id,
        (d.netted_lots)::double precision AS netted_lots,
        (v_run.requested_by)::varchar AS created_by,
        (v_run.requested_by)::varchar AS updated_by,
        (current_timestamp)::timestamp without time zone AS created_timestamp,
        (current_timestamp)::timestamp without time zone AS updated_timestamp
    FROM pg_temp.rb_deal d
    LEFT JOIN cloned_security_info_table s
      ON s.tenant_id = v_tenant
     AND s.business_unit = v_bu
     AND s.security_id = d.security_id
    LEFT JOIN pg_temp.rb_pricing a
      ON a.security_id = d.security_id
    LEFT JOIN pg_temp.rb_iv iv
      ON iv.security_id = d.security_id
     AND iv.subportfolio = d.subportfolio
    LEFT JOIN pg_temp.rb_tv tv
      ON tv.security_id = d.security_id
     AND tv.subportfolio = d.subportfolio
    LEFT JOIN pg_temp.rb_cv cv
      ON cv.security_id = d.security_id
     AND cv.subportfolio = d.subportfolio
    LEFT JOIN pg_temp.rb_group tg
      ON tg.security_id = d.security_id
    LEFT JOIN derivative_type_table dt
      ON dt.tenant_id = v_tenant
     AND lower(dt.derivative_type) = lower(CASE WHEN s.security_id IS NOT NULL
                                                  THEN s.derivative_type ELSE d.derivative_type END)
     AND lower(dt.status) = 'active'
    LEFT JOIN pg_temp.rb_fx fx
      ON fx.trade_id = d.trade_id;

    GET DIAGNOSTICS v_count = ROW_COUNT;
    RAISE NOTICE 'recon_traders % insert: % ms, total % ms, rows %', p_run_id,
        round(extract(epoch FROM clock_timestamp() - v_t) * 1000),
        round(extract(epoch FROM clock_timestamp() - v_t0) * 1000), v_count;
    RETURN v_count;
END;
$function$;


-- TZT (OGP): lot_mult1 / mult_factor come from extract_mult_factor_table (hours per month, +24 Feb of years 28/32/36/40),
-- same rule as helper_settle_pricing_and_traders_pricing_view (tzt-v2). All other products/BUs unchanged (pm1 values).
-- A TZT id without a valid month letter gives NULL, as in that view, not the product master 744.
-- recon_materialize_actual v7 = v6 + the DELETE of the run's old rows filters on tenant_id, business_unit, settlement_date and run_id (10 Dec 2026, speed step 2),
--  so it uses index ix_recon_actual_published (tenant_id, business_unit, settlement_date, run_id) instead of scanning recon_actual_snapshot. The values are the ones
--  this function writes on every row (v_tenant, v_bu, v_settlement_date), so the same rows are deleted. Nothing else changes.
-- recon_materialize_actual v6 = v5 + instrument_class and instrument_family from derivative_type_table (tenant, lower(derivative_type), status active),
--  ported from Pramod's branch fix/recon-instrument-classification (521645b, same text). Nothing else changes. Rule recon-instr-01: no duplicate active types.
-- recon_materialize_actual v5 = v4 with stage 7 (rb_fx) corrected to MATLAB: BU-aware product code (fn_recon_invenio_product_code),
-- the full fx_nc_factor_view rules (fn_recon_fx_nc_factor_value) and case-insensitive rate lookups. Nothing else changed.
-- recon_materialize_actual_v4 = previous version + source_trade_id (trade id as in the live deal tables, without the business-unit suffix).
-- recon_materialize_actual
-- Source of truth: D:/oga/analysis/recon-generic-2026-10-06/04_recon_materializers_staged_original_names.sql (2026-10-07 08:12),
-- the staged materializer under the original name; prod runs the same logic (verified 2026-10-12, only logging style differs).
-- To change this function edit this file and raise the id of the one changeset that runs it (the _vN in the file name is not the changeset version).
CREATE OR REPLACE FUNCTION recon_materialize_actual(p_run_id uuid)
RETURNS bigint
LANGUAGE plpgsql
SET search_path FROM CURRENT
SET work_mem = '256MB'
SET plan_cache_mode = 'force_custom_plan'
SET jit = off
SET enable_nestloop = off
AS $function$
DECLARE
    v_run              recon_refresh_run%ROWTYPE;
    v_tenant           varchar;
    v_bu               varchar;
    v_date             date;
    v_settlement_date  date;
    v_vdt_max          date;
    v_count            bigint;
    v_t0               timestamptz := clock_timestamp();
    v_t                timestamptz := clock_timestamp();
BEGIN
    SELECT * INTO STRICT v_run
    FROM recon_refresh_run
    WHERE uuid = p_run_id
      AND view_type = 'SETTLE_ACTUAL_PRICING';

    v_tenant          := v_run.tenant_id;
    v_bu              := upper(trim(v_run.business_unit));
    v_date            := v_run.resolved_value_date;
    v_settlement_date := v_run.resolved_settlement_date;

    -- BU's current valuation date (helper_barrier_monitoring_view cut-off)
    SELECT MAX(vdt.value_date) INTO v_vdt_max
    FROM valuation_date_table vdt
    WHERE vdt.tenant_id = v_tenant
      AND vdt.business_unit = v_bu;

    IF to_regclass('pg_temp.rb_fy') IS NOT NULL THEN DROP TABLE pg_temp.rb_fy; END IF;

    CREATE TEMP TABLE rb_fy ON COMMIT DROP AS
    WITH fx_fix AS (
        -- one fixing row per trade (latest), only used for the 5 fixing BUs
        SELECT DISTINCT ON (f.trade_id)
               f.trade_id, f.fixing_date, f.fixing_rate
        FROM fixing_table f
        WHERE f.tenant_id = v_tenant
          AND f.business_unit = v_bu
          AND v_bu IN ('OG2','OGP','RBA','RBC','USG')
        ORDER BY f.trade_id, f.fixing_date DESC NULLS LAST
    )
    SELECT
        cdt.trade_id,
        cdt.security_id,
        cdt.portfolio,
        cdt.subportfolio,
        cdt.parent_trade_id,
        cdt.transaction_date,
        cdt.market_action,
        cdt.original_lots,
        cdt.premium            AS original_premium,
        vfy.financial_year,
        pft.premium            AS current_premium,
        l.active_lots,
        cdt.counterparty_parent,
        cdt.contract_number,
        cdt.instrument,
        cdt.opt_periodicity,
        cdt.execution_broker,
        cdt.clearing_broker,
        cdt.exe_type,
        cdt.brokerage_rate_type,
        cdt.spcl_rate,
        CASE WHEN v_bu IN ('OG2','OGP','RBA','RBC','USG')
             THEN fx.fixing_date ELSE cdt.fixing_date END AS fixing_date,
        cdt.is_fixing_done,
        cdt.trade_source,
        cdt.trade_category,
        cdt.trader_name,
        cdt.deal_status        AS ticket_deal_status,   -- deal ticket's own Live/Dead
        cdt.reset_status,
        cdt.reset_date,
        cdt.netting_status,
        cdt.netting_date,
        cdt.netted_lots,
        cdt.subcontract_number,
        cdt.netting_id
    FROM latest_active_lot l
    JOIN cloned_deal_ticket_table cdt
      ON cdt.tenant_id = l.tenant_id
     AND cdt.business_unit = l.business_unit
     AND cdt.trade_id = l.trade_id
     AND cdt.is_latest_version = 1
    JOIN valuation_financial_year_view vfy
      ON vfy.tenant_id = l.tenant_id
     AND vfy.business_unit = l.business_unit
    JOIN premium_fy_table pft
      ON pft.tenant_id = l.tenant_id
     AND pft.business_unit = l.business_unit
     AND pft.trade_id = l.trade_id
     AND pft.financial_year = vfy.financial_year
    LEFT JOIN fx_fix fx
      ON fx.trade_id = l.trade_id
    WHERE l.tenant_id = v_tenant
      AND l.business_unit = v_bu
      AND cdt.transaction_date < v_date
      AND (   v_bu NOT IN ('ALM','BKR','EBO','GPC','OAD','ODR','OG2','OGP','SPC','STG','TSY','USG')
           OR lower(cdt.subportfolio) NOT LIKE 'conso%');

    ANALYZE pg_temp.rb_fy;
        RAISE NOTICE 'recon_actual % rb_fy: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();


    -- =====================================================================
    -- STAGE 2: rb_barrier  - 1 row per security
    -- helper_barrier_monitoring_view semantics: every monitoring row up to
    -- the BU's (current) valuation date, MAX of the breach flags.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_barrier') IS NOT NULL THEN DROP TABLE pg_temp.rb_barrier; END IF;

    CREATE TEMP TABLE rb_barrier ON COMMIT DROP AS
    SELECT bmt.security_id,
           MAX(bmt.isbarrier1_breached) AS isbarrier1_breached,
           MAX(bmt.isbarrier2_breached) AS isbarrier2_breached
    FROM barrier_monitoring_table bmt
    WHERE bmt.tenant_id = v_tenant
      AND bmt.business_unit = v_bu
      AND bmt.value_date <= v_vdt_max
      AND bmt.security_id IN (SELECT f.security_id FROM pg_temp.rb_fy f)
    GROUP BY bmt.security_id;

    ANALYZE pg_temp.rb_barrier;
        RAISE NOTICE 'recon_actual % rb_barrier: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();


    -- =====================================================================
    -- STAGE 3: rb_deal  - 1 row per trade
    -- Same columns, CASE and WHERE as recon_deal_status_source,
    -- incl. the reset rule (PF6 PF9 QF1 QF2 RBA RBC RBH). Title case.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_deal') IS NOT NULL THEN DROP TABLE pg_temp.rb_deal; END IF;

    CREATE TEMP TABLE rb_deal ON COMMIT DROP AS
    SELECT
        d.portfolio::text            AS portfolio,
        d.subportfolio::text         AS subportfolio,
        d.parent_trade_id::text      AS parent_trade_id,
        d.trade_id::text             AS trade_id,
        d.transaction_date::date     AS transaction_date,
        d.security_id::text          AS security_id,
        d.market_action::text        AS market_action,
        d.original_lots::numeric     AS original_lots,
        d.original_premium::numeric  AS original_premium,
        d.financial_year::text       AS financial_year,
        d.current_premium::numeric   AS current_premium,
        d.active_lots::numeric       AS active_lots,
        d.counterparty_parent::text  AS counterparty_parent,
        d.contract_number::text      AS contract_number,
        d.instrument::text           AS instrument,
        d.opt_periodicity::text      AS opt_periodicity,
        s.maturity_date::date        AS maturity_date,
        s.derivative_type::text      AS derivative_type,
        s.contract_month::text       AS contract_month,
        s.strike::numeric            AS strike,
        s.barrier1_level::numeric    AS barrier_level,
        (COALESCE(b.isbarrier1_breached, 0) <> 0) AS isbarrier1_breached,
        v_date            AS value_date,
        s.settlement_source::text    AS settlement_source,
        CASE
            WHEN s.maturity_date < v_date
              OR (v_bu IN ('PF6','PF9','QF1','QF2','RBA','RBC','RBH')
                  AND d.reset_status IS NOT NULL AND d.reset_date <= v_date)
              OR (d.netting_status = 'fully_netted' AND d.netting_date <= v_date)
              OR (s.derivative_type ILIKE '%out%' AND COALESCE(b.isbarrier1_breached, 0) <> 0)
            THEN 'Dead' ELSE 'Live'
        END                          AS deal_status,
        d.execution_broker::text     AS execution_broker,
        d.clearing_broker::text      AS clearing_broker,
        d.exe_type::text             AS exe_type,
        d.brokerage_rate_type::text  AS brokerage_rate_type,
        d.spcl_rate::numeric         AS spcl_rate,
        d.subcontract_number::text   AS subcontract_number,
        d.netting_status::text       AS netting_status,
        d.netting_id::text           AS netting_id,
        d.netted_lots::numeric       AS netted_lots,
        d.fixing_date::date          AS fixing_date,
        d.trade_source::text         AS trade_source,
        d.trade_category::text       AS trade_category,
        d.trader_name::text          AS trader_name,
        -- extra columns for later stages (not in recon_deal_status_source)
        d.is_fixing_done,
        d.ticket_deal_status::text   AS ticket_deal_status
    FROM pg_temp.rb_fy d
    LEFT JOIN cloned_security_info_table s
      ON s.tenant_id = v_tenant
     AND s.business_unit = v_bu
     AND s.security_id = d.security_id
    LEFT JOIN pg_temp.rb_barrier b
      ON b.security_id = d.security_id
    WHERE
          s.maturity_date < v_date
       OR (v_bu IN ('PF6','PF9','QF1','QF2','RBA','RBC','RBH')
           AND d.reset_status IS NOT NULL AND d.reset_date <= v_date)
       OR (d.netting_status = 'fully_netted' AND d.netting_date <= v_date)
       OR (s.derivative_type ILIKE '%out%' AND COALESCE(b.isbarrier1_breached, 0) <> 0)
       OR (
            (v_bu NOT IN ('PF6','PF9','QF1','QF2','RBA','RBC','RBH')
             OR d.reset_status IS NULL OR d.reset_date > v_date)
            AND (
                 s.maturity_date IS NULL
              OR (d.netting_status = 'fully_netted' AND d.netting_date > v_date)
              OR (v_date <= s.maturity_date
                  AND d.netting_status IN ('not_netted','partially_netted')
                  AND (s.derivative_type NOT ILIKE '%out%'
                       OR COALESCE(b.isbarrier1_breached, 0) = 0))
            )
       );

    ANALYZE pg_temp.rb_deal;
        RAISE NOTICE 'recon_actual % rb_deal: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();


    -- =====================================================================
    -- STAGE 4: run securities and (security, subportfolio) keys
    -- Everything after this point is computed only for these.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_sec') IS NOT NULL THEN DROP TABLE pg_temp.rb_sec; END IF;
    CREATE TEMP TABLE rb_sec ON COMMIT DROP AS
    SELECT DISTINCT d.security_id
    FROM pg_temp.rb_deal d
    WHERE d.security_id IS NOT NULL;
    ANALYZE pg_temp.rb_sec;
        RAISE NOTICE 'recon_actual % rb_sec: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();

    IF to_regclass('pg_temp.rb_key') IS NOT NULL THEN DROP TABLE pg_temp.rb_key; END IF;
    CREATE TEMP TABLE rb_key ON COMMIT DROP AS
    SELECT DISTINCT d.security_id, d.subportfolio
    FROM pg_temp.rb_deal d
    WHERE d.security_id IS NOT NULL
      AND d.subportfolio IS NOT NULL;
    ANALYZE pg_temp.rb_key;
        RAISE NOTICE 'recon_actual % rb_key: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();


    -- =====================================================================
    -- STAGE 5: rb_group - trade group per security (unchanged logic)
    -- =====================================================================
    IF to_regclass('pg_temp.rb_group') IS NOT NULL THEN DROP TABLE pg_temp.rb_group; END IF;
    CREATE TEMP TABLE rb_group ON COMMIT DROP AS
    SELECT DISTINCT d.security_id, d.derivative_type,
        CASE
            WHEN d.derivative_type ILIKE 'vanilla%' AND d.settlement_source = 'otc' THEN 'OTC'
            WHEN d.derivative_type ILIKE 'vanilla%' AND d.settlement_source = 'exchange_traded' THEN 'OFUT'
            ELSE t.group_type::text
        END AS group_type
    FROM pg_temp.rb_deal d
    LEFT JOIN derivative_type_table t
      ON t.tenant_id = v_tenant
     AND t.derivative_type = d.derivative_type;
    ANALYZE pg_temp.rb_group;
        RAISE NOTICE 'recon_actual % rb_group: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();


    -- =====================================================================
    -- STAGE 6: rb_pricing - recon_pricing_attributes_source logic,
    -- run securities only. p_actual: ACTUAL = true.
    -- Same 21-column DISTINCT as the original.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_cm') IS NOT NULL THEN DROP TABLE pg_temp.rb_cm; END IF;
    CREATE TEMP TABLE rb_cm ON COMMIT DROP AS
    SELECT *
    FROM recon_currency_multiplier_source(
            v_tenant, v_date, true);   -- ACTUAL: actual = true
    ANALYZE pg_temp.rb_cm;
        RAISE NOTICE 'recon_actual % rb_cm: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();

    IF to_regclass('pg_temp.rb_pricing') IS NOT NULL THEN DROP TABLE pg_temp.rb_pricing; END IF;
    CREATE TEMP TABLE rb_pricing ON COMMIT DROP AS
    SELECT DISTINCT
        s.security_id::text            AS security_id,
        u1.underlying_id::text         AS underlying1_id,
        u2.underlying_id::text         AS underlying2_id,
        pm1.bbg_product_code::text     AS product_code1,
        u2.invenio_product_code::text  AS product_code2,
        cm1.curr_mult                  AS curr_mult1,
        cm2.curr_mult                  AS curr_mult2,
        CASE WHEN v_bu = 'OGP' AND pm1.bbg_product_code = 'TZT' THEN
              em.lot_mult::numeric + CASE WHEN em.month_label = 'G' AND right(rtrim(s.underlying1_id), 2) IN ('28','32','36','40') THEN 24 ELSE 0 END
             ELSE pm1.lot_mult::numeric END::numeric AS lot_mult1,
        pm2.lot_mult::numeric          AS lot_mult2,
        cm1.nc_factor                  AS nc_factor1,
        cm2.nc_factor                  AS nc_factor2,
        pm1.is_delta_curr_exp::numeric AS is_delta_curr_exp,
        pm1.is_pnl_curr_exp::numeric   AS is_pnl_curr_exp,
        CASE WHEN v_bu = 'OGP' AND pm1.bbg_product_code = 'TZT' THEN
              em.mult_factor::numeric + CASE WHEN em.month_label = 'G' AND right(rtrim(s.underlying1_id), 2) IN ('28','32','36','40') THEN 24 ELSE 0 END
             ELSE pm1.murex_mult::numeric END::numeric AS mult_factor,
        cm1.murex_nc_factor            AS nc_factor,
        pm1.product_name::text         AS product_name,
        pm1.price_conv_factor::numeric AS conv_factor,
        pm1.asset_class::text          AS asset_class,
        pm1.curr_mult_type::text       AS curr_mult_type,
        pm1.invenio_product_code::text AS invenio_product_code,
        pm1.exchange_name::text        AS exchange_name
    FROM cloned_security_info_table s
    JOIN pg_temp.rb_sec r
      ON r.security_id = s.security_id
    LEFT JOIN underlying_list_table u1
      ON u1.tenant_id = v_tenant AND u1.underlying_id = s.underlying1_id
    LEFT JOIN underlying_list_table u2
      ON u2.tenant_id = v_tenant AND u2.underlying_id = s.underlying2_id
    LEFT JOIN product_master_table pm1
      ON pm1.tenant_id = v_tenant AND pm1.invenio_product_code = s.product_code
    LEFT JOIN extract_mult_factor_table em
      ON v_bu = 'OGP' AND pm1.bbg_product_code = 'TZT'
     AND em.month_label = upper(left(substring(s.underlying1_id FROM '(\S+)\s*$'), 1))
    LEFT JOIN product_master_table pm2
      ON pm2.tenant_id = v_tenant AND pm2.invenio_product_code = u2.invenio_product_code
    LEFT JOIN pg_temp.rb_cm cm1
      ON cm1.invenio_product_code = s.product_code
    LEFT JOIN pg_temp.rb_cm cm2
      ON cm2.invenio_product_code = u2.invenio_product_code
    WHERE s.tenant_id = v_tenant
      AND s.business_unit = v_bu;
    ANALYZE pg_temp.rb_pricing;
        RAISE NOTICE 'recon_actual % rb_pricing: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();


    -- =====================================================================
    -- STAGE 7: rb_fx - recon_fx_nc_factor_source logic, run trades only.
    -- Same eligible-deal join (all versions of the trade), CASE, DISTINCT.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_fx') IS NOT NULL THEN DROP TABLE pg_temp.rb_fx; END IF;
    CREATE TEMP TABLE rb_fx ON COMMIT DROP AS
    WITH eligible_deal AS MATERIALIZED (
        SELECT d.trade_id, d.is_fixing_done, d.security_id, s.underlying1_id, s.currency,
               s.derivative_type, s.product_code
        FROM cloned_deal_ticket_table d
        JOIN cloned_security_info_table s
          ON s.tenant_id = d.tenant_id
         AND s.business_unit = d.business_unit
         AND s.security_id = d.security_id
        WHERE d.tenant_id = v_tenant
          AND d.business_unit = v_bu
          AND d.trade_id IN (SELECT x.trade_id FROM pg_temp.rb_deal x)
    ),
    -- the day's rates keyed on upper(underlying_id): MySQL matched underlying_id case-insensitively
    day_rates AS MATERIALIZED (
        SELECT DISTINCT ON (upper(x.underlying_id))
               upper(x.underlying_id) AS uid, x.settle_value
        FROM underlying_settle_value_table x
        WHERE x.tenant_id = v_tenant
          AND x.value_date = v_date
        ORDER BY upper(x.underlying_id), x.underlying_id
    )
    SELECT DISTINCT
        d.trade_id::text AS trade_id,
        fn_recon_fx_nc_factor_value(
            v_bu, d.derivative_type, d.product_code, pm.curr_mult_type, d.is_fixing_done::numeric,
            pm.constant_nc_factor::numeric, pm.constant_curr_mult::numeric, f.fixing_rate::numeric,
            conversion.settle_value::numeric, underlying.settle_value::numeric)::numeric AS fx_nc_factor
    FROM eligible_deal d
    LEFT JOIN underlying_list_table ul
      ON ul.tenant_id = v_tenant AND ul.underlying_id = d.underlying1_id
    LEFT JOIN product_master_table pm
      ON pm.tenant_id = v_tenant
     AND pm.invenio_product_code = fn_recon_invenio_product_code(
            v_bu, ul.underlying_id, ul.invenio_product_code, d.derivative_type, d.security_id, d.currency)
    LEFT JOIN fixing_table f
      ON f.tenant_id = v_tenant
     AND f.business_unit = v_bu
     AND f.trade_id = d.trade_id
    LEFT JOIN day_rates conversion
      ON conversion.uid = upper(pm.curr_mult_factor)
    LEFT JOIN day_rates underlying
      ON underlying.uid = upper(d.underlying1_id);
    ANALYZE pg_temp.rb_fx;
        RAISE NOTICE 'recon_actual % rb_fx: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();


    -- =====================================================================
    -- STAGE 8a (ACTUAL): rb_aiv - input_security_last_actual_value_view
    -- logic for the run's securities and the run date. Same columns, joins,
    -- filters and DISTINCT. The view only has rows for GPC RBA RBC RMC.
    -- Security qualifies: security_info_table Active, a Live latest deal in
    -- deal_ticket_table, maturity >= settlement date.
    -- =====================================================================
    IF to_regclass('pg_temp.rb_aiv') IS NOT NULL THEN DROP TABLE pg_temp.rb_aiv; END IF;
    CREATE TEMP TABLE rb_aiv ON COMMIT DROP AS
    WITH sec AS (
        SELECT s.*
        FROM security_info_table s
        JOIN pg_temp.rb_sec r
          ON r.security_id = s.security_id
        WHERE v_bu IN ('GPC','RBA','RBC','RMC')
          AND s.tenant_id = v_tenant
          AND s.business_unit = v_bu
          AND s.status = 'Active'
          AND EXISTS (SELECT 1 FROM deal_ticket_table dt
                      WHERE dt.tenant_id = s.tenant_id
                        AND dt.business_unit = s.business_unit
                        AND dt.security_id = s.security_id
                        AND dt.deal_status = 'Live'
                        AND (dt.is_latest_version = 1 OR dt.is_latest_version IS NULL))
    )
    SELECT DISTINCT
        s.tenant_id, s.business_unit, s.security_id,
        sp.settlement_price,
        s.currency,
        v.value_date,
        s.maturity_date                AS maturity,
        s.derivative_type              AS opt_type,
        s.underlying1_id               AS p1_name,
        s.underlying2_id               AS p2_name,
        CASE WHEN v_bu = 'RBA' AND lower(s.currency) <> 'cny'
             THEN us1.settle_value ELSE ua1.settle_value END  AS p1_settleprice,
        CASE WHEN v_bu = 'RBA' AND lower(s.currency) <> 'cny'
             THEN cus2.settle_value ELSE cua2.settle_value END AS p2_settleprice,
        CASE WHEN v_bu NOT IN ('RBA','RMC') OR lower(s.derivative_type) LIKE '%_disc_%'
             THEN ua1.risk_free_rate ELSE 0::double precision END AS rf_rate1,
        cua2.risk_free_rate            AS rf_rate2,
        ua1.div_yield                  AS p1_div_yield,
        cua2.div_yield                 AS p2_div_yield,
        s.strike,
        sv1.settle_vol                 AS p1_vol,
        csv2.settle_vol                AS p2_vol,
        s.vol1_id, s.vol2_id, s.strike1, s.strike2,
        sc.correlation                 AS correl_12,
        pm.tick_size,
        s.quanto_type, s.barrier_type, s.barrier_obs_type,
        s.barrier1_level,
        s.barrier1_obs_startdate       AS barrier1_obs_sd,
        s.barrier1_obs_enddate         AS barrier1_obs_ed,
        s.barrier1_rebate,
        bm.isbarrier1_breached         AS isbarrier1breached,
        s.barrier2_level,
        s.barrier2_obs_startdate       AS barrier2_obs_sd,
        s.barrier2_obs_enddate         AS barrier2_obs_ed,
        s.barrier2_rebate,
        bm.isbarrier2_breached         AS isbarrier2breached,
        s.averaging_frequency          AS avg_freq,
        s.averaging_startdate          AS avg_sd,
        s.averaging_enddate            AS avg_ed,
        am.average_till_now            AS avg_till_now,
        s.accumulation_frequency       AS accum_freq,
        s.accumulation_startdate       AS accum_sd,
        s.accumulation_enddate         AS accum_ed,
        acm.accumulation_till_now      AS accum_till_now,
        s.settlement_source,
        v.settlement_date,
        fmd.fixing_date,
        ua1.settle_value * cm.const_curr_mult_factor AS cs_asset_price
    FROM sec s
    JOIN valuation_date_table v
      ON v.tenant_id = s.tenant_id
     AND v.business_unit = s.business_unit
     AND v.value_date = v_date
    LEFT JOIN settlement_price_table sp
      ON sp.tenant_id = s.tenant_id AND sp.security_id = s.security_id AND sp.value_date = v.value_date
    LEFT JOIN derivative_type_call_put_id_mapping_table cpm      -- no tenant filter, as in the view
      ON upper(cpm.derivative_type) = upper(s.derivative_type)
    LEFT JOIN settlement_vol_surf_table sv1
      ON sv1.tenant_id = s.tenant_id AND sv1.vol_id = s.vol1_id
     AND sv1.strike = COALESCE(s.strike1, s.strike) AND sv1.value_date = v.value_date
     AND upper(sv1.call_put_id) = upper(cpm.call_put_id)
    LEFT JOIN cloned_settlement_vol_surf_table csv2
      ON csv2.tenant_id = s.tenant_id AND csv2.vol_id = s.vol2_id
     AND csv2.strike = COALESCE(s.strike2, s.strike) AND csv2.value_date = v.value_date
     AND upper(csv2.call_put_id) = upper(cpm.call_put_id)
    LEFT JOIN underlying_actual_value_table ua1
      ON ua1.tenant_id = s.tenant_id AND ua1.underlying_id = s.underlying1_id AND ua1.value_date = v.value_date
    LEFT JOIN cloned_underlying_actual_value_table cua2
      ON cua2.tenant_id = s.tenant_id AND cua2.underlying_id = s.underlying2_id AND cua2.value_date = v.value_date
    LEFT JOIN underlying_settle_value_table us1
      ON us1.tenant_id = s.tenant_id AND us1.underlying_id = s.underlying1_id AND us1.value_date = v.value_date
     AND v_bu = 'RBA'
    LEFT JOIN cloned_underlying_settle_value_table cus2
      ON cus2.tenant_id = s.tenant_id AND cus2.underlying_id = s.underlying2_id AND cus2.value_date = v.value_date
     AND v_bu = 'RBA'
    LEFT JOIN settlement_correl_surf_table sc
      ON sc.tenant_id = s.tenant_id AND sc.vol_id_1 = s.vol1_id AND sc.vol_id_2 = s.vol2_id
     AND sc.strike = s.strike AND upper(sc.call_put_flag) = upper(s.derivative_type)
     AND sc.value_date = v.value_date
    LEFT JOIN pg_temp.rb_barrier bm                                   -- = helper_barrier_monitoring_view
      ON bm.security_id = s.security_id
    LEFT JOIN average_monitoring am
      ON am.tenant_id = s.tenant_id AND am.business_unit = s.business_unit
     AND am.security_id = s.security_id AND am.value_date = v.value_date
    LEFT JOIN security_accumulation_till_now_monitoring_table acm
      ON acm.tenant_id = s.tenant_id AND acm.business_unit = s.business_unit
     AND acm.security_id = s.security_id AND acm.value_date = v.value_date
    LEFT JOIN underlying_list_table ul
      ON ul.tenant_id = s.tenant_id AND ul.underlying_id = s.underlying1_id
    LEFT JOIN product_master_table pm
      ON pm.tenant_id = s.tenant_id AND pm.invenio_product_code = ul.invenio_product_code
    LEFT JOIN composwap_mapping_table cm
      ON cm.tenant_id = s.tenant_id AND cm.product_code = ul.invenio_product_code
     AND cm.currency = s.currency AND cm.status = 'Active'
     AND v_bu = 'RMC'
    LEFT JOIN fxoption_maturity_date_table fmd
      ON fmd.tenant_id = s.tenant_id AND fmd.business_unit = s.business_unit
     AND fmd.security_id = s.security_id
     AND v_bu = 'RMC'
    WHERE s.maturity_date >= v.settlement_date;
    ANALYZE pg_temp.rb_aiv;
        RAISE NOTICE 'recon_actual % rb_aiv: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();


    -- =====================================================================
    -- STAGE 8b (ACTUAL): actual values, vols, fixing, structure - run keys
    -- (fixing / structure: all matching rows, exactly like the current join)
    -- =====================================================================
    IF to_regclass('pg_temp.rb_av') IS NOT NULL THEN DROP TABLE pg_temp.rb_av; END IF;
    CREATE TEMP TABLE rb_av ON COMMIT DROP AS
    SELECT av.*
    FROM security_last_actual_value_table av
    JOIN pg_temp.rb_sec r ON r.security_id = av.security_id
    WHERE av.tenant_id = v_tenant
      AND av.business_unit = v_bu
      AND av.value_date = v_date;
    ANALYZE pg_temp.rb_av;
        RAISE NOTICE 'recon_actual % rb_av: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();

    IF to_regclass('pg_temp.rb_acv') IS NOT NULL THEN DROP TABLE pg_temp.rb_acv; END IF;
    CREATE TEMP TABLE rb_acv ON COMMIT DROP AS
    SELECT cv.*
    FROM calculated_last_actual_vol_table cv
    JOIN pg_temp.rb_sec r ON r.security_id = cv.security_id
    WHERE cv.tenant_id = v_tenant
      AND cv.business_unit = v_bu;
    ANALYZE pg_temp.rb_acv;
        RAISE NOTICE 'recon_actual % rb_acv: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();

    IF to_regclass('pg_temp.rb_fixing') IS NOT NULL THEN DROP TABLE pg_temp.rb_fixing; END IF;
    CREATE TEMP TABLE rb_fixing ON COMMIT DROP AS
    SELECT f.trade_id, f.fixing_rate
    FROM fixing_table f
    WHERE f.tenant_id = v_tenant
      AND f.business_unit = v_bu
      AND f.trade_id IN (SELECT d.trade_id FROM pg_temp.rb_deal d);
    ANALYZE pg_temp.rb_fixing;
        RAISE NOTICE 'recon_actual % rb_fixing: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();

    IF to_regclass('pg_temp.rb_structure') IS NOT NULL THEN DROP TABLE pg_temp.rb_structure; END IF;
    CREATE TEMP TABLE rb_structure ON COMMIT DROP AS
    SELECT st.*
    FROM recon_structure_name_source(v_tenant, v_bu) st
    WHERE st.contract_number IN (SELECT d.contract_number FROM pg_temp.rb_deal d);
    ANALYZE pg_temp.rb_structure;
        RAISE NOTICE 'recon_actual % rb_structure: % ms', p_run_id, round(extract(epoch FROM clock_timestamp() - v_t) * 1000); v_t := clock_timestamp();


    -- =====================================================================
    -- STAGE 9 (ACTUAL): final INSERT into recon_actual_snapshot
    -- Explicit columns replace to_jsonb(d)||s||iv||a||build_object and
    -- jsonb_populate_record. Per column the highest-priority source wins
    -- when its row exists:  computed > a > iv > s > d.
    -- =====================================================================
    DELETE FROM recon_actual_snapshot WHERE tenant_id = v_tenant AND business_unit = v_bu AND settlement_date = v_settlement_date AND run_id = p_run_id;

    INSERT INTO recon_actual_snapshot (
        uuid,
        run_id,
        tenant_id,
        business_unit,
        settlement_date,
        asset_class,
        group_type,
        trade_id,
        source_trade_id,
        parent_trade_id,
        instrument,
        portfolio,
        subportfolio,
        product_code,
        value_date,
        security_id,
        derivative_type,
        instrument_class,
        instrument_family,
        counterparty_parent,
        contract_number,
        currency,
        transaction_date,
        maturity_date,
        contract_month,
        p1_name,
        p2_name,
        p1_settleprice,
        p2_settleprice,
        strike,
        barrier1_level,
        vol1_id,
        vol2_id,
        p1_vol,
        p2_vol,
        correl_12,
        barrier1_hit,
        deal_status,
        market_action,
        original_lots,
        active_lots,
        lot_mult1,
        curr_mult1,
        mult_factor,
        option_settlement_price,
        current_premium,
        original_premium,
        actual_price,
        actual_delta_1,
        actual_delta_2,
        actual_gamma_11,
        actual_gamma_12,
        actual_gamma_21,
        actual_gamma_22,
        actual_vega_1,
        actual_vega_2,
        actual_theta,
        actual_chi,
        actual_delta_curr_exp,
        actual_pnl_curr_exp,
        mtm_usd,
        mtm_nc,
        cumulative_mtm_usd,
        cumulative_mtm_nc,
        realised_mtm_usd,
        unrealised_mtm_usd,
        realised_mtm_nc,
        unrealised_mtm_nc,
        premium_paid,
        market_value,
        realised_cash_balance,
        unrealised_cash_balance,
        execution_broker,
        clearing_broker,
        exe_type,
        brokerage_rate_type,
        spcl_rate,
        opt_periodicity,
        subcontract_number,
        netting_status,
        netting_id,
        netted_lots,
        is_fixing_done,
        fixing_date,
        fixing_rate,
        trade_source,
        trade_category,
        trader_name,
        p1_actual_settleprice,
        p2_actual_settleprice,
        actual_curr_mult1,
        mtm_cny,
        cumulative_mtm_cny,
        realised_mtm_cny,
        unrealised_mtm_cny,
        structure_name,
        new_current_premium,
        new_trade_id,
        h_p,
        created_by,
        updated_by,
        created_timestamp,
        updated_timestamp
    )
    SELECT
        (gen_random_uuid())::uuid AS uuid,
        (p_run_id)::uuid AS run_id,
        (v_tenant)::varchar AS tenant_id,
        (v_bu)::varchar AS business_unit,
        (v_settlement_date)::date AS settlement_date,
        (CASE WHEN a.security_id IS NOT NULL THEN a.asset_class END)::varchar AS asset_class,
        (tg.group_type)::varchar AS group_type,
        (d.trade_id)::varchar AS trade_id,
        (d.trade_id)::varchar AS source_trade_id,
        (d.parent_trade_id)::varchar AS parent_trade_id,
        (d.instrument)::varchar AS instrument,
        (d.portfolio)::varchar AS portfolio,
        (d.subportfolio)::varchar AS subportfolio,
        (a.product_code1)::varchar AS product_code,
        (v_date)::date AS value_date,
        (CASE WHEN a.security_id IS NOT NULL THEN a.security_id ELSE CASE WHEN iv.security_id IS NOT NULL THEN iv.security_id ELSE CASE WHEN s.security_id IS NOT NULL THEN s.security_id ELSE d.security_id END END END)::varchar AS security_id,
        (CASE WHEN s.security_id IS NOT NULL THEN s.derivative_type ELSE d.derivative_type END)::varchar AS derivative_type,
        dt.instrument_class::varchar AS instrument_class,
        dt.instrument_family::varchar AS instrument_family,
        (d.counterparty_parent)::varchar AS counterparty_parent,
        (d.contract_number)::varchar AS contract_number,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.currency ELSE CASE WHEN s.security_id IS NOT NULL THEN s.currency END END)::varchar AS currency,
        (d.transaction_date)::date AS transaction_date,
        (CASE WHEN s.security_id IS NOT NULL THEN s.maturity_date ELSE d.maturity_date END)::date AS maturity_date,
        (CASE WHEN s.security_id IS NOT NULL THEN s.contract_month ELSE d.contract_month END)::varchar AS contract_month,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.p1_name END)::varchar AS p1_name,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.p2_name END)::varchar AS p2_name,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.p1_settleprice END)::double precision AS p1_settleprice,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.p2_settleprice END)::double precision AS p2_settleprice,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.strike ELSE CASE WHEN s.security_id IS NOT NULL THEN s.strike ELSE d.strike END END)::double precision AS strike,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.barrier1_level ELSE CASE WHEN s.security_id IS NOT NULL THEN s.barrier1_level END END)::double precision AS barrier1_level,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.vol1_id ELSE CASE WHEN s.security_id IS NOT NULL THEN s.vol1_id END END)::varchar AS vol1_id,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.vol2_id ELSE CASE WHEN s.security_id IS NOT NULL THEN s.vol2_id END END)::varchar AS vol2_id,
        (cv.p1_vol)::double precision AS p1_vol,
        (cv.p2_vol)::double precision AS p2_vol,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.correl_12 END)::double precision AS correl_12,
        (CASE WHEN d.isbarrier1_breached THEN 1 ELSE 0 END)::integer AS barrier1_hit,
        (d.deal_status)::varchar AS deal_status,
        (d.market_action)::varchar AS market_action,
        (d.original_lots)::double precision AS original_lots,
        (d.active_lots)::double precision AS active_lots,
        (CASE WHEN a.security_id IS NOT NULL THEN a.lot_mult1 END)::double precision AS lot_mult1,
        (CASE WHEN a.security_id IS NOT NULL THEN a.curr_mult1 END)::double precision AS curr_mult1,
        (CASE WHEN a.security_id IS NOT NULL THEN a.mult_factor END)::double precision AS mult_factor,
        (NULL)::double precision AS option_settlement_price,
        (d.current_premium)::double precision AS current_premium,
        (d.original_premium)::double precision AS original_premium,
        (av.actual_price)::double precision AS actual_price,
        (av.actual_delta_1 * d.active_lots)::double precision AS actual_delta_1,
        (av.actual_delta_2 * d.active_lots)::double precision AS actual_delta_2,
        (av.actual_gamma_11 * d.active_lots * a.lot_mult1 / NULLIF(a.curr_mult1, 0))::double precision AS actual_gamma_11,
        (av.actual_gamma_12 * d.active_lots * a.lot_mult1 / NULLIF(a.curr_mult1, 0))::double precision AS actual_gamma_12,
        (av.actual_gamma_21 * d.active_lots * a.lot_mult1 / NULLIF(a.curr_mult1, 0))::double precision AS actual_gamma_21,
        (av.actual_gamma_22 * d.active_lots * a.lot_mult1 / NULLIF(a.curr_mult1, 0))::double precision AS actual_gamma_22,
        (av.actual_vega_1 * d.active_lots * a.mult_factor * a.nc_factor)::double precision AS actual_vega_1,
        (av.actual_vega_2 * d.active_lots * a.mult_factor * a.nc_factor)::double precision AS actual_vega_2,
        (av.actual_theta * d.active_lots * a.mult_factor * a.nc_factor)::double precision AS actual_theta,
        (av.actual_chi * d.active_lots * a.mult_factor * a.nc_factor)::double precision AS actual_chi,
        (av.actual_curr_exp * a.is_delta_curr_exp)::double precision AS actual_delta_curr_exp,
        (av.actual_curr_exp * a.is_pnl_curr_exp)::double precision AS actual_pnl_curr_exp,
        ((av.actual_price - d.current_premium) * d.active_lots * a.mult_factor * a.nc_factor * COALESCE(fx.fx_nc_factor, 1))::double precision AS mtm_usd,
        ((av.actual_price - d.current_premium) * d.active_lots * a.mult_factor)::double precision AS mtm_nc,
        ((av.actual_price - d.original_premium) * d.active_lots * a.mult_factor * a.nc_factor * COALESCE(fx.fx_nc_factor, 1))::double precision AS cumulative_mtm_usd,
        ((av.actual_price - d.original_premium) * d.active_lots * a.mult_factor)::double precision AS cumulative_mtm_nc,
        (CASE WHEN d.deal_status = 'Dead' THEN (av.actual_price - d.current_premium) * d.active_lots * a.mult_factor * a.nc_factor * COALESCE(fx.fx_nc_factor, 1) ELSE 0 END)::double precision AS realised_mtm_usd,
        (CASE WHEN d.deal_status = 'Live' THEN (av.actual_price - d.current_premium) * d.active_lots * a.mult_factor * a.nc_factor * COALESCE(fx.fx_nc_factor, 1) ELSE 0 END)::double precision AS unrealised_mtm_usd,
        (CASE WHEN d.deal_status = 'Dead' THEN (av.actual_price - d.current_premium) * d.active_lots * a.mult_factor ELSE 0 END)::double precision AS realised_mtm_nc,
        (CASE WHEN d.deal_status = 'Live' THEN (av.actual_price - d.current_premium) * d.active_lots * a.mult_factor ELSE 0 END)::double precision AS unrealised_mtm_nc,
        (d.original_lots * d.current_premium * a.mult_factor)::double precision AS premium_paid,
        (d.active_lots * av.actual_price * a.mult_factor)::double precision AS market_value,
        (NULL)::double precision AS realised_cash_balance,
        (NULL)::double precision AS unrealised_cash_balance,
        (d.execution_broker)::varchar AS execution_broker,
        (d.clearing_broker)::varchar AS clearing_broker,
        (d.exe_type)::varchar AS exe_type,
        (d.brokerage_rate_type)::varchar AS brokerage_rate_type,
        (d.spcl_rate)::double precision AS spcl_rate,
        (d.opt_periodicity)::varchar AS opt_periodicity,
        (d.subcontract_number)::varchar AS subcontract_number,
        (d.netting_status)::varchar AS netting_status,
        (d.netting_id)::varchar AS netting_id,
        (d.netted_lots)::double precision AS netted_lots,
        (NULL)::integer AS is_fixing_done,
        (CASE WHEN iv.security_id IS NOT NULL THEN iv.fixing_date ELSE d.fixing_date END)::date AS fixing_date,
        (f.fixing_rate)::double precision AS fixing_rate,
        (d.trade_source)::varchar AS trade_source,
        (d.trade_category)::varchar AS trade_category,
        (d.trader_name)::varchar AS trader_name,
        (NULL)::double precision AS p1_actual_settleprice,
        (NULL)::double precision AS p2_actual_settleprice,
        (NULL)::double precision AS actual_curr_mult1,
        (NULL)::double precision AS mtm_cny,
        (NULL)::double precision AS cumulative_mtm_cny,
        (NULL)::double precision AS realised_mtm_cny,
        (NULL)::double precision AS unrealised_mtm_cny,
        (st.structure_name)::varchar AS structure_name,
        (NULL)::double precision AS new_current_premium,
        (NULL)::varchar AS new_trade_id,
        (NULL)::varchar AS h_p,
        (v_run.requested_by)::varchar AS created_by,
        (v_run.requested_by)::varchar AS updated_by,
        (current_timestamp)::timestamp without time zone AS created_timestamp,
        (current_timestamp)::timestamp without time zone AS updated_timestamp
    FROM pg_temp.rb_deal d
    LEFT JOIN cloned_security_info_table s
      ON s.tenant_id = v_tenant
     AND s.business_unit = v_bu
     AND s.security_id = d.security_id
    LEFT JOIN pg_temp.rb_pricing a
      ON a.security_id = d.security_id
    LEFT JOIN pg_temp.rb_aiv iv
      ON iv.security_id = d.security_id
    LEFT JOIN pg_temp.rb_av av
      ON av.security_id = d.security_id
    LEFT JOIN pg_temp.rb_acv cv
      ON cv.security_id = d.security_id
    LEFT JOIN pg_temp.rb_group tg
      ON tg.security_id = d.security_id
    LEFT JOIN derivative_type_table dt
      ON dt.tenant_id = v_tenant
     AND lower(dt.derivative_type) = lower(CASE WHEN s.security_id IS NOT NULL
                                                  THEN s.derivative_type ELSE d.derivative_type END)
     AND lower(dt.status) = 'active'
    LEFT JOIN pg_temp.rb_fx fx
      ON fx.trade_id = d.trade_id
    LEFT JOIN pg_temp.rb_fixing f
      ON f.trade_id = d.trade_id
    LEFT JOIN pg_temp.rb_structure st
      ON st.contract_number = d.contract_number;

    GET DIAGNOSTICS v_count = ROW_COUNT;
    RAISE NOTICE 'recon_actual % insert: % ms, total % ms, rows %', p_run_id,
        round(extract(epoch FROM clock_timestamp() - v_t) * 1000),
        round(extract(epoch FROM clock_timestamp() - v_t0) * 1000), v_count;
    RETURN v_count;
END;
$function$;

-- Result: three rows, all true
SELECT p.proname, position('extract_mult_factor_table' IN p.prosrc) > 0 AS tzt_month_hours,
       md5(replace(p.prosrc, chr(13), '')) IN ('7dc754adce09d77e7edd733c4ab151f6', 'efe67f7e5ff6cf39b5f07602d4cbc2a1', 'f4c436ece589882ca47477eff535ee2e') AS installed_ok, p.proconfig
FROM pg_proc p WHERE p.pronamespace = 'opera'::regnamespace AND p.proname IN ('recon_materialize_settle', 'recon_materialize_traders', 'recon_materialize_actual')
ORDER BY 1;
