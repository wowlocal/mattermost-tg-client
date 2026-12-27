-- Fetch one explicitly requested private voice comment. See docs/relay-dialog-feedback.md.
-- psql -X -qAt -v channel_id=... -v voice_id=... -f tools/relay-dialog-feedback-voice.sql
\set ON_ERROR_STOP on
BEGIN READ ONLY;
SELECT convert_from(pvalue, 'UTF8')::jsonb->>'voice_m4a'
FROM pluginkeyvaluestore
WHERE pluginid = 'org.relaychat.browser'
  AND pkey = 'dialogfeedback:v1:' || :'channel_id' || ':' || :'voice_id'
  AND :'channel_id' ~ '^[a-z0-9]{26}$'
  AND :'voice_id' ~ '^[A-Za-z0-9_-]{8,64}$';
COMMIT;
