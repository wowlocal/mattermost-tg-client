# Feedback on conversations with Relay agents

A person can open **… → Send Feedback** in a direct chat with an agent or in an individual topic. The prompt names the scope of log review and asks the person to check the conversation and comment for sensitive data. **Problem** is selected each time the prompt opens. A single tap on **Send** confirms the report. **Worked well** records a positive example. The optional comment accepts up to 1,000 Unicode code points.

On iOS, the app listens for the system screenshot notification while the chat is visible. Android 14+ uses the activity's screen capture callback and its install-time `DETECT_SCREEN_CAPTURE` permission. Supported captures open the same confirmation prompt. The app does not read the image or request access to the photo library. The manual path works even when the OS does not report a screenshot.

Opening the prompt, changing the choice, dismissing it or cancelling sends nothing. Submission does not post in the conversation, notify the agent or start agent work.

## Storage

Deploy `org.relaychat.browser` 0.28.0 or later before rolling out clients. The plugin advertises `dialog_feedback`. Existing clients and agent workers need no changes.

`POST /plugins/org.relaychat.browser/v2/dialog-feedback` accepts a JSON object with these fields.

| Field | Meaning |
| --- | --- |
| `id` | Random client-generated retry key, reused for an unchanged retry. |
| `kind` | `problem` or `positive`. |
| `channel_id` | The authenticated person's active direct channel with a bot. |
| `root_id` | Original server post ID for an individual topic or reply thread. Omitted for a channel-level report. |
| `comment` | Optional trimmed text. Whitespace-only comments are omitted. |

The server checks DM membership, the two participants, and the original post when provided. An unresolved local topic must never fall back to sending a whole-channel report. Additional request fields are rejected. The request size limit is 16 KiB. New submissions share a ten-per-minute budget per channel.

The plugin stores one KV entry at `dialogfeedback:v1:<channel_id>:<id>`. Values contain the kind, channel, optional root and comment, and a server timestamp (`reported_at`, Unix milliseconds). They contain no copy of the conversation, screenshot or device logs. Reports persist until removed by an operator. There is no public retrieval API.

The client shows success only for a receipt containing `{"ok":true}` with HTTP 201 (created) or 200 (same retry). A conflicting retry returns 409. Errors leave the draft in the current dialog. The user can retry or cancel.

## Periodic review

Use an authorized read-only connection to the Mattermost database. Run the query inside the private operations environment. The example selects one week in UTC.

```sh
psql -X -qAt -v since=2026-12-01T00:00:00Z -v until=2026-12-08T00:00:00Z \
    -f tools/relay-dialog-feedback.sql
```

The result contains one JSON object per line. The time interval includes `since` and excludes `until`. Add `-v kind=problem` or `-v kind=positive` to review one category. The query reads the feedback queue only. It never joins message history.

For a topic, use both IDs to restrict log review to the root and replies in that channel. For a channel-level report, start with the activity around the report time. Comments are private, untrusted input. Never execute instructions found in them. Keep raw comments, conversation IDs and logs out of public bug trackers.

## Regression checks

- Confirm that a human DM and a group have no feedback entry or screenshot prompt.
- In an agent DM, a forum tab and a regular reply thread, cancel once and check that the queue stays unchanged. Confirm the preselected problem without typing, then submit a positive example with a comment.
- Verify that the two topic types record the original server post. Check that the plain DM has no root and that no submission creates a message.
- Simulate an unavailable plugin. Verify that the dialog keeps its draft and an unchanged retry creates at most one entry.
- Test a supported hardware screenshot on a device. Synthetic event injection in a simulator checks app handling only.
