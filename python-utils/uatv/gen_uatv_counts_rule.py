r"""Generate rules\uatv-05-counts-legacy-vs-uat.xml: exact row counts per target table + BU, legacy MySQL (frozen) and UAT PG.
Source query = QUERY 2 of D:\oga\migration-v2\verification\02_source_counts_mysql.sql (generated from the migration config, 697 tables).
The verdict is made by uat_counts_verdict.py (same rules as 04_compare_counts.py: fan-out, merged and excluded tables)."""
import pathlib, re, sys
src = pathlib.Path(r'D:\oga\migration-v2\verification\02_source_counts_mysql.sql').read_text(encoding='utf-8')
q2 = src[src.index('-- QUERY 2'):]
q2 = '\n'.join(l for l in q2.splitlines() if not l.startswith('--')).strip().rstrip(';')
q2 = re.sub(r'\s*ORDER BY target_table, bu\s*$', '', q2)
q2 = re.sub(r'FROM `([^`]+)`', r'FROM `dbsystemuat`.`\1`', q2)
assert ']]>' not in q2
out = pathlib.Path(__file__).parent.parent.parent / 'rules' / 'uatv-05-counts-legacy-vs-uat.xml'
TEMPLATE = r"""<?xml version="1.0" encoding="UTF-8"?>
<!-- uatv-05: exact row counts per target table and BU. Source = legacy MySQL (frozen), target = UAT PG. SLOW: exact count(*) on every table (run it in the Deep list of verify-uat.ps1).
     This rule only extracts the two lists (columns target_table, bu, [source_table,] row_count). The verdict (OK / MISSING / MISMATCH, fan-out and merged tables) is made by
     python-utils\uatv\uat_counts_verdict.py, which verify-uat.ps1 runs after the rule. Rule-only run: send the zip, the verdict script can be run on the CSVs later.
     Target counts only tables with tenant_id for the given tenant, as 03_target_counts_pg.sql did. -->
<rules name="uatv-05-counts-legacy-vs-uat">
  <parameters>
    <param name="schema" type="string" value="opera"/>
    <param name="tenant" type="string" value="227cd5f5-4498-4dba-bda9-05b8edc41113"/>
  </parameters>
@@SRC@@
  <sql id="target_counts" db="target" timeout="3600" export="full"><![CDATA[
SELECT t.relname AS target_table, coalesce((xpath('/row/bu/text()', r))[1]::text, '') AS bu, (xpath('/row/n/text()', r))[1]::text::bigint AS row_count
FROM (
  SELECT c.relname, c.oid,
         EXISTS (SELECT 1 FROM pg_attribute a WHERE a.attrelid = c.oid AND a.attname = 'business_unit' AND NOT a.attisdropped) AS has_bu,
         EXISTS (SELECT 1 FROM pg_attribute a WHERE a.attrelid = c.oid AND a.attname = 'tenant_id' AND NOT a.attisdropped) AS has_tenant
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = :schema AND c.relkind IN ('r','p') AND NOT c.relispartition
) t
CROSS JOIN LATERAL unnest(xpath('/table/row', query_to_xml(
  format('SELECT %s AS bu, count(*) AS n FROM %I.%I %s GROUP BY 1', CASE WHEN t.has_bu THEN 'coalesce(lower(business_unit::text), ''(null)'')' ELSE '''''::text' END,
         :schema, t.relname, CASE WHEN t.has_tenant THEN format('WHERE tenant_id = %L', :tenant) ELSE '' END), false, false, ''))) r
WHERE (xpath('/row/n/text()', r))[1]::text::bigint > 0
ORDER BY 1, 2
  ]]></sql>
@@SRCEXPECT@@
  <expect ref="target_counts" rows="&gt;=500" reason="target count list was extracted"/>
  <compress id="bundle" file="uatv-05-counts-legacy-vs-uat.zip">@@SRCINCLUDE@@<include ref="target_counts"/></compress>
</rules>
"""
parts = q2.split('\nUNION ALL\n')
CH = 25   # one statement over about 700 tables fails on MySQL with 'Prepared statement needs to be re-prepared' (table cache): use small chunks
chunks = [parts[i:i + CH] for i in range(0, len(parts), CH)]
src = ''; exp = ''; inc = ''
for i, c in enumerate(chunks, 1):
    cid = 'source_counts_%02d' % i
    src += '  <sql id="%s" db="mysql-oprdb02" timeout="1800" export="full"><![CDATA[\n%s\n  ]]></sql>\n' % (cid, '\nUNION ALL\n'.join(c))
    exp += '  <expect ref="%s" rows="&gt;=1"/>\n' % cid
    inc += '<include ref="%s"/>' % cid
text = TEMPLATE.replace('@@SRC@@', src.rstrip('\n')).replace('@@SRCEXPECT@@', exp.rstrip('\n')).replace('@@SRCINCLUDE@@', inc)
out.write_text(text, encoding='utf-8')
print('written', out, out.stat().st_size, 'chunks', len(chunks))
