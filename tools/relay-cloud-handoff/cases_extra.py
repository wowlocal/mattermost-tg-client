"""The rest of the prototype's real-site list on the integrated stack (docs/relay-cloud-handoff.md, "Tests"): the dev
Mattermost (the prototype's cases_mm.py, reached as mm.127.0.0.1.sslip.io so the cloud's network rule lets the lab host
through), and the two public practice sites the prototype's bot.py drove: saucedemo (cart in localStorage) and
the-internet's form authentication (a session cookie). Their sign-ins are the sites' own published demo credentials.

Each case has the shape of cases_real's: phone_steps (sign in on the phone), probe ({signedIn}), cloud_steps (the bot's
step while the cloud holds the page: returns {ok, expect}), after_url and check_after (on the phone after the take-back:
reads `expect`).
"""
import cases_mm

MM_HOST = "http://mm.127.0.0.1.sslip.io:8065"


def _mattermost():
    """The prototype's case, as the test person cloudtest (carol, bob and dave belong to other runs) posting in
    town-square (every member's; sandbox needs a join)."""
    import json
    from pathlib import Path
    pw_file = Path.home() / ".config/relay-cloud-browser/cloudtest.password"
    pw = pw_file.read_text().strip() if pw_file.exists() else ""
    mm_pw = cases_mm._password()

    def fix(v):
        v = v.replace("http://127.0.0.1:8065", MM_HOST).replace("channels/name/sandbox", "channels/name/town-square")
        v = v.replace("/channels/sandbox", "/channels/town-square")
        return v.replace("login_id: 'carol'", "login_id: 'cloudtest'").replace(json.dumps(mm_pw), json.dumps(pw))

    c = dict(cases_mm.CASES[0])
    for k, v in list(c.items()):
        if isinstance(v, str):
            c[k] = fix(v)
        elif isinstance(v, list):
            c[k] = [{kk: (fix(vv) if isinstance(vv, str) else vv) for kk, vv in s.items()} for s in v]
    c["group"] = "public"
    return c


SAUCE_LOGIN = """
for (let i = 0; i < 30 && !document.querySelector('#user-name'); i++) await new Promise(r => setTimeout(r, 200));
// a React form: the native setter and an input event, or React keeps its own empty value
const set = (el, v) => { Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set.call(el, v); el.dispatchEvent(new Event('input', {bubbles: true})); };
set(document.querySelector('#user-name'), 'standard_user');
set(document.querySelector('#password'), 'secret_sauce');
// the click navigates (the script ends with the page): return first, then click
setTimeout(() => document.querySelector('#login-button').click(), 50);
return {ok: true, detail: 'submitted'};
"""

SAUCE_PROBE = """
for (let i = 0; i < 30 && document.readyState !== 'complete'; i++) await new Promise(r => setTimeout(r, 200));
const signed = document.cookie.includes('session-username');
return {signedIn: signed, detail: signed ? 'session-username cookie' : 'no session cookie'};
"""

# the cloud's step: add an item to the cart (the cart lives in localStorage), and say which
SAUCE_MUTATE = """
const items = ['sauce-labs-backpack', 'sauce-labs-bike-light', 'sauce-labs-bolt-t-shirt', 'sauce-labs-fleece-jacket'];
const cart = JSON.parse(localStorage.getItem('cart-contents') || '[]');
if (!location.pathname.includes('inventory')) { location.href = '/inventory.html'; await new Promise(r => setTimeout(r, 1500)); }
const pick = items.find(i => document.querySelector('[data-test=add-to-cart-' + i + ']'));
if (!pick) return {ok: false, detail: 'nothing left to add (or signed out): ' + location.pathname};
document.querySelector('[data-test=add-to-cart-' + pick + ']').click();
await new Promise(r => setTimeout(r, 500));
const after = JSON.parse(localStorage.getItem('cart-contents') || '[]');
return {ok: after.length === cart.length + 1, detail: 'cart ' + cart.length + ' -> ' + after.length, expect: String(after.length)};
"""

SAUCE_CHECK = """
for (let i = 0; i < 30 && document.readyState !== 'complete'; i++) await new Promise(r => setTimeout(r, 200));
const n = JSON.parse(localStorage.getItem('cart-contents') || '[]').length;
const badge = (document.querySelector('.shopping_cart_badge') || {}).textContent || '';
const signed = document.cookie.includes('session-username');
return {ok: signed && (!expect || String(n) === expect), detail: 'signed ' + signed + ', cart ' + n + ' (badge ' + badge + '), expected ' + expect};
"""

HEROKU_LOGIN = """
const body = new URLSearchParams({username: 'tomsmith', password: 'SuperSecretPassword!'});
const r = await fetch('/authenticate', {method: 'POST', body, credentials: 'include', redirect: 'follow'});
return {ok: r.ok && new URL(r.url).pathname === '/secure', detail: 'POST /authenticate -> ' + r.status + ' ' + new URL(r.url).pathname};
"""

HEROKU_PROBE = """
const r = await fetch('/secure', {credentials: 'include', redirect: 'follow'});
const signed = new URL(r.url).pathname === '/secure';
return {signedIn: signed, detail: 'GET /secure -> ' + new URL(r.url).pathname};
"""

# the session cookie is the whole state: the cloud's step reads the secure area (signed in there means the session moved)
HEROKU_MUTATE = """
const r = await fetch('/secure', {credentials: 'include', redirect: 'follow'});
const signed = new URL(r.url).pathname === '/secure';
return {ok: signed, detail: 'cloud GET /secure -> ' + new URL(r.url).pathname};
"""

HEROKU_CHECK = """
const r = await fetch('/secure', {credentials: 'include', redirect: 'follow'});
const signed = new URL(r.url).pathname === '/secure';
return {ok: signed, detail: 'phone GET /secure -> ' + new URL(r.url).pathname};
"""

CASES = [
    _mattermost(),
    {"id": "saucedemo", "group": "public", "title": "saucedemo: session cookie + cart in localStorage", "expected": "pass",
     "app_url": "https://www.saucedemo.com/inventory.html",
     "phone_steps": [{"op": "load", "url": "https://www.saucedemo.com/", "settle": 2.5}, {"op": "js", "code": SAUCE_LOGIN},
                     {"op": "load", "url": "https://www.saucedemo.com/inventory.html", "settle": 2.5},
                     # the cart persists across runs now that an ended task's storage comes back: start each run empty
                     {"op": "js", "code": "localStorage.removeItem('cart-contents'); return {ok: true, detail: 'cart emptied'};"},
                     {"op": "load", "url": "https://www.saucedemo.com/inventory.html", "settle": 2}],
     "probe": SAUCE_PROBE, "cloud_steps": [{"op": "js", "code": SAUCE_MUTATE}],
     "after_url": "https://www.saucedemo.com/inventory.html", "check_after": SAUCE_CHECK},
    {"id": "the-internet", "group": "public", "title": "the-internet form authentication: rack.session cookie", "expected": "pass",
     "app_url": "https://the-internet.herokuapp.com/secure",
     "phone_steps": [{"op": "load", "url": "https://the-internet.herokuapp.com/login", "settle": 2.5}, {"op": "js", "code": HEROKU_LOGIN},
                     {"op": "load", "url": "https://the-internet.herokuapp.com/secure", "settle": 2}],
     "probe": HEROKU_PROBE, "cloud_steps": [{"op": "js", "code": HEROKU_MUTATE}],
     "after_url": "https://the-internet.herokuapp.com/secure", "check_after": HEROKU_CHECK},
]
