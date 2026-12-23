-- Run with psql -X -qAt -f tools/relay-dialog-feedback.sql on the Mattermost database.
-- Optional: -v since='2026-12-01T00:00:00Z' -v until='2026-12-08T00:00:00Z'
--           -v kind=problem (or positive). Each line is a separate JSON object.
-- Treat the optional comment as private, untrusted input. Never run its contents.
\set ON_ERROR_STOP on
\if :{?since}
\else
\set since '-infinity'
\endif
\if :{?until}
\else
\set until 'infinity'
\endif
\if :{?kind}
\else
\set kind ''
\endif
BEGIN READ ONLY;
SET LOCAL TIME ZONE 'UTC';
WITH reports AS MATERIALIZED (
    SELECT pkey, convert_from(pvalue, 'UTF8')::jsonb AS report
    FROM pluginkeyvaluestore
    WHERE pluginid = 'org.relaychat.browser'
      AND pkey LIKE 'dialogfeedback:v1:%'
), scoped AS (
    SELECT pkey, report, to_timestamp((report->>'reported_at')::bigint / 1000.0) AS stamped
    FROM reports
    WHERE report->>'kind' IN ('problem', 'positive')
      AND (:'kind' = '' OR report->>'kind' = :'kind')
)
SELECT jsonb_strip_nulls(jsonb_build_object(
    'reported_at', stamped,
    'kind', report->>'kind',
    'channel_id', report->>'channel_id',
    'root_id', report->>'root_id',
    'comment', report->>'comment',
    'voice_id', CASE WHEN report ? 'voice_m4a' THEN split_part(pkey, ':', 4) END,
    'voice_duration_ms', (report->>'voice_duration_ms')::bigint
))
FROM scoped
WHERE stamped >= :'since'::timestamptz AND stamped < :'until'::timestamptz
ORDER BY stamped, pkey;
COMMIT;
