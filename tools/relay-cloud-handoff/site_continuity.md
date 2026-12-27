# Site continuity in the Relay cloud browser

Use a synthetic account, a dedicated local Mattermost and the local fixture. No external website or user
data is needed. A successful state transfer and a single browser document are different properties.

The probe gives each case a synthetic HttpOnly cookie on a redirect. The page has a form, a basket,
local storage and tab storage. Its document marker lives only in memory. The site records the peer of
the TCP connection, HTTP version, headers and their order, a digest of the cookie header and 39 page
values. Use synthetic text only. Local evidence includes those test values and browser properties.
The checker reports changed field names only.

## Start the isolated site

Use the Standard browser image or another Linux image containing Python 3 and aiohttp. The listener
is published only on the host's loopback interface. The container runs a private origin and a TCP
forwarder that can change its source address between requests. It forwards the request bytes unchanged.
Each response closes the connection so the next request uses the new path.

```sh
cd tools/relay-cloud-handoff
state=$(mktemp -d)
mkdir "$state/switch" "$state/records"
docker run --rm --init --name relay-continuity-test \
  --user "$(id -u):$(id -g)" -p 127.0.0.1:18978:18978 \
  -v "$PWD:/case:ro" -v "$state:/lab" \
  --entrypoint python "$IMAGE" -B /case/site_probe.py --container --state /lab
```

Set `IMAGE` to the local image tag. Keep the two directories private. Use a second terminal with
the same `state` value to run the test. The browser services and test devices must be able to
reach this loopback origin. Use the existing lab-only loopback setting and an Android test
device's port reverse. Keep production address checks intact.

## Exercise one case

Choose a unique lower-case name containing letters, digits or hyphens. Use that exact name as the
task and in the URL. The example uses `mint1`.

1. Open `http://127.0.0.1:18978/start/mint1` through the agent. Wait for the redirected page.
   Use **Save on phone** or **Save in cloud** and set a short test note.
2. Select **Report state** at each point in the table. The numbers stand for the last octets of
   `127.0.0.2` and `127.0.0.3`. Use `touch "$state/switch/mint1"` to select 3 and
   `rm "$state/switch/mint1"` to return to 2. A case beginning on 3 needs its file before the open.
3. For a transfer in each direction, change the note, the saved state and the basket exactly once
   between the two middle checks. Preserve the same input across each transition itself.
4. Check the task's holder, permission and action count independently through the client and plugin.
   The script checks only what the fixture can observe.

| Scenario | Check points in order | Peer suffix |
| --- | --- | --- |
| `first-open` | Allow a new bot, then switch the path without another open | 3 2 |
| `continuous` | Visible, hidden or process stopped, after the agent edit, visible again | 2 3 3 2 |
| `choice` | Before the question, after decline or withdrawal, path restored | 2 3 2 |
| `choice-allowed` | Before the question, after Allow once, path restored, after the authorized action | 2 3 2 2 |
| `manual` | Cloud, native page, after the person's edit, back in cloud | 3 2 2 3 |
| `phone` | Phone, cloud, after the agent edit, phone | 2 3 3 2 |
| `phone-brief` | Same as phone with a brief hide and return before the actual transfer | 2 2 3 3 2 |

```sh
python3 -B test_check_site.py
python3 -B check_site.py "$state/records/fixture.jsonl" continuous mint1
```

A zero exit requires exactly one original navigation and one loaded document, an authenticated
unchanged cookie header, the expected source addresses, complete measurements and no other difference
across a transfer. The ordinary WebView migration is a negative control and should fail this check
even if all state and actions survived. A missing measurement also fails it.

This HTTP lab tests two private loopback paths. It does not measure a public carrier address, TLS,
third-party tracking or every possible browser feature. A passing run establishes continuity of
the tested tab across the recorded events. A fresh WebView has a different JavaScript runtime.
