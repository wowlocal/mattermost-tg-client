#!/usr/bin/env python3
"""Bean & Co.: a fake coffee shop for testing app tasks (docs/relay-widget-tasks.md). No real money, no real orders.

Product pages, a cart, sign-in, checkout, a pay step and an order confirmation with an order number, on 127.0.0.1.
The Android emulator reaches it through `adb reverse tcp:8931 tcp:8931`.

    python3 tools/relay-fake-shop/shop.py [--port 8931] [--log <dir>]

Account: carol@example.com / beans123 (and bob@example.com / beans123). Orders are appended to <log>/orders.jsonl and
listed at /api/orders; /api/reset clears carts, sessions and orders.
"""

from __future__ import annotations

import argparse
import html
import json
import secrets
import threading
import time
import urllib.parse
from datetime import date, timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

PRODUCTS = {
    "guji": {"name": "Ethiopia Guji", "notes": "Peach, jasmine, black tea", "price": 12.45, "weight": "250 g"},
    "huila": {"name": "Colombia Huila", "notes": "Red apple, caramel, cocoa", "price": 10.90, "weight": "250 g"},
    "santos": {"name": "Brazil Santos", "notes": "Hazelnut, milk chocolate", "price": 8.75, "weight": "500 g"},
}
ACCOUNTS = {"carol@example.com": ("beans123", "Carol Example", "12 Roastery Lane, 10115 Berlin"),
            "bob@example.com": ("beans123", "Bob Example", "3 Espresso Street, 80331 Munich")}
SHIPPING = {"standard": ("Standard (3–4 days)", 3.90, 4), "express": ("Express (next day)", 7.90, 1)}

lock = threading.Lock()
carts: dict[str, dict[str, int]] = {}      # visitor id → product → quantity
sessions: dict[str, str] = {}              # session token → email
checkouts: dict[str, dict] = {}            # visitor id → {address, shipping}
orders: list[dict] = []
log_dir: Path | None = None
next_order = [1042]

STYLE = """
body{font:16px -apple-system,system-ui,sans-serif;margin:0;background:#faf7f2;color:#2b2118}
header{background:#3b2a1e;color:#fff;padding:14px 16px;display:flex;justify-content:space-between;align-items:center}
header a{color:#fff;text-decoration:none} main{padding:16px;max-width:560px;margin:auto}
.card{background:#fff;border-radius:12px;padding:14px;margin:12px 0;box-shadow:0 1px 3px #0001}
button,.button{background:#7a4b2a;color:#fff;border:0;border-radius:10px;padding:12px 16px;font-size:16px;display:inline-block;text-decoration:none}
button.pay{background:#1d7a3a;width:100%;font-size:18px} input,select{font-size:16px;padding:10px;border:1px solid #ccb;border-radius:8px;width:100%;box-sizing:border-box;margin:6px 0 12px}
.muted{color:#776} .price{font-weight:600} table{width:100%;border-collapse:collapse} td{padding:6px 0}
"""


def page(title: str, body: str, visitor: str = "", user: str | None = None) -> bytes:
    count = sum(carts.get(visitor, {}).values())
    who = f"Signed in as {html.escape(user)}" if user else "<a href=\"/signin\">Sign in</a>"
    return (f"<!doctype html><html><head><meta charset=utf-8><meta name=viewport content=\"width=device-width,initial-scale=1\">"
            f"<title>{html.escape(title)} · Bean &amp; Co.</title><style>{STYLE}</style></head><body>"
            f"<header><a href=\"/\"><b>☕ Bean &amp; Co.</b></a><span><a href=\"/cart\">Cart ({count})</a> · {who}</span></header>"
            f"<main>{body}</main></body></html>").encode()


def money(x: float) -> str:
    return f"€{x:.2f}"


class Shop(BaseHTTPRequestHandler):
    server_version = "BeanAndCo/1.0"

    def log_message(self, fmt, *args):  # quiet
        pass

    # MARK: plumbing

    def cookies(self) -> dict[str, str]:
        out = {}
        for part in (self.headers.get("Cookie") or "").split(";"):
            k, _, v = part.strip().partition("=")
            if k:
                out[k] = v
        return out

    def visitor(self) -> tuple[str, bool]:
        v = self.cookies().get("bc_visitor")
        if v:
            return v, False
        return secrets.token_hex(8), True

    def user(self) -> str | None:
        return sessions.get(self.cookies().get("bc_session", ""))

    def form(self) -> dict[str, str]:
        n = int(self.headers.get("Content-Length") or 0)
        data = self.rfile.read(n).decode() if n else ""
        return {k: v[0] for k, v in urllib.parse.parse_qs(data).items()}

    def send(self, status: int, body: bytes, ctype="text/html; charset=utf-8", headers=None, new_visitor=None):
        self.send_response(status)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        if new_visitor:
            self.send_header("Set-Cookie", f"bc_visitor={new_visitor}; Path=/; Max-Age=2592000; SameSite=Lax")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def redirect(self, to: str, extra_cookie: str | None = None, new_visitor=None):
        headers = {"Location": to}
        self.send_response(303)
        for k, v in headers.items():
            self.send_header(k, v)
        if extra_cookie:
            self.send_header("Set-Cookie", extra_cookie)
        if new_visitor:
            self.send_header("Set-Cookie", f"bc_visitor={new_visitor}; Path=/; Max-Age=2592000; SameSite=Lax")
        self.send_header("Content-Length", "0")
        self.end_headers()

    # MARK: routes

    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        path, query = url.path, urllib.parse.parse_qs(url.query)
        visitor, new = self.visitor()
        user = self.user()
        if path == "/api/orders":
            with lock:
                return self.send(200, json.dumps(orders, ensure_ascii=False).encode(), "application/json")
        if path == "/api/reset":
            with lock:
                carts.clear(), sessions.clear(), checkouts.clear(), orders.clear()
            return self.send(200, b'{"ok":true}', "application/json")
        if path == "/":
            items = "".join(
                f"<div class=card><a href=\"/p/{pid}\"><b>{html.escape(p['name'])}</b></a> <span class=muted>{p['weight']}</span>"
                f"<div class=muted>{html.escape(p['notes'])}</div><div class=price>{money(p['price'])}</div></div>"
                for pid, p in PRODUCTS.items())
            return self.send(200, page("Coffee beans", "<h2>Coffee beans</h2>" + items, visitor, user), new_visitor=visitor if new else None)
        if path.startswith("/p/") and path[3:] in PRODUCTS:
            pid = path[3:]
            p = PRODUCTS[pid]
            options = "".join(f"<option value={n}>{n}</option>" for n in range(1, 7))
            body = (f"<h2>{html.escape(p['name'])}</h2><div class=card><div class=muted>{html.escape(p['notes'])} · {p['weight']}</div>"
                    f"<p class=price>{money(p['price'])}</p><form method=post action=/cart/add><input type=hidden name=product value={pid}>"
                    f"<label for=qty>Quantity</label><select id=qty name=qty>{options}</select>"
                    f"<label for=grind>Grind</label><select id=grind name=grind><option>Whole bean</option><option>Espresso</option><option>Filter</option></select>"
                    f"<button type=submit>Add to cart</button></form></div>")
            return self.send(200, page(p["name"], body, visitor, user), new_visitor=visitor if new else None)
        if path == "/cart":
            cart = carts.get(visitor, {})
            if not cart:
                return self.send(200, page("Cart", "<h2>Your cart</h2><p>Your cart is empty. <a href=/>Browse beans</a></p>", visitor, user), new_visitor=visitor if new else None)
            rows = "".join(f"<tr><td>{q} × {html.escape(PRODUCTS[pid]['name'])}</td><td align=right>{money(q * PRODUCTS[pid]['price'])}</td></tr>"
                           for pid, q in cart.items())
            subtotal = sum(q * PRODUCTS[pid]["price"] for pid, q in cart.items())
            body = (f"<h2>Your cart</h2><div class=card><table>{rows}<tr><td><b>Subtotal</b></td><td align=right><b>{money(subtotal)}</b></td></tr></table></div>"
                    f"<form method=post action=/cart/clear style=display:inline><button type=submit style=background:#999>Empty cart</button></form> "
                    f"<a class=button href=/checkout>Checkout</a>")
            return self.send(200, page("Cart", body, visitor, user), new_visitor=visitor if new else None)
        if path == "/signin":
            nxt = html.escape(query.get("next", ["/"])[0])
            error = "<p style=color:#b00>Wrong email or password.</p>" if query.get("error") else ""
            body = (f"<h2>Sign in</h2>{error}<div class=card><form method=post action=/signin><input type=hidden name=next value=\"{nxt}\">"
                    f"<label for=email>Email</label><input id=email name=email type=email autocomplete=username>"
                    f"<label for=password>Password</label><input id=password name=password type=password autocomplete=current-password>"
                    f"<button type=submit>Sign in</button></form></div>")
            return self.send(200, page("Sign in", body, visitor, user), new_visitor=visitor if new else None)
        if path == "/checkout":
            if not carts.get(visitor):
                return self.redirect("/cart")
            if not user:
                return self.redirect("/signin?next=/checkout")
            address = ACCOUNTS[user][2]
            ship = "".join(f"<option value={k}>{v[0]} — {money(v[1])}</option>" for k, v in SHIPPING.items())
            body = (f"<h2>Checkout</h2><div class=card><form method=post action=/checkout><label for=address>Delivery address</label>"
                    f"<input id=address name=address value=\"{html.escape(address)}\"><label for=shipping>Delivery</label>"
                    f"<select id=shipping name=shipping>{ship}</select><button type=submit>Continue to payment</button></form></div>")
            return self.send(200, page("Checkout", body, visitor, user))
        if path == "/pay":
            co = checkouts.get(visitor)
            if not co or not carts.get(visitor) or not user:
                return self.redirect("/checkout")
            subtotal = sum(q * PRODUCTS[pid]["price"] for pid, q in carts[visitor].items())
            ship_name, ship_cost, _ = SHIPPING[co["shipping"]]
            total = subtotal + ship_cost
            rows = "".join(f"<tr><td>{q} × {html.escape(PRODUCTS[pid]['name'])}</td><td align=right>{money(q * PRODUCTS[pid]['price'])}</td></tr>"
                           for pid, q in carts[visitor].items())
            body = (f"<h2>Payment</h2><div class=card><table>{rows}<tr><td>{html.escape(ship_name)}</td><td align=right>{money(ship_cost)}</td></tr>"
                    f"<tr><td><b>Total</b></td><td align=right><b>{money(total)}</b></td></tr></table>"
                    f"<p class=muted>Deliver to: {html.escape(co['address'])}</p><p>Pay with: Visa •••• 4242 (saved)</p></div>"
                    f"<form method=post action=/pay><button class=pay type=submit>Pay {money(total)}</button></form>")
            return self.send(200, page("Payment", body, visitor, user))
        if path.startswith("/order/"):
            oid = path[len("/order/"):]
            order = next((o for o in orders if o["order_id"] == oid), None)
            if not order:
                return self.send(404, page("Not found", "<p>No such order.</p>", visitor, user))
            lines = "".join(f"<li>{l['qty']} × {html.escape(l['name'])}</li>" for l in order["lines"])
            body = (f"<h2>Thank you, your order is placed!</h2><div class=card><p>Order number <b id=order-number>{oid}</b></p>"
                    f"<ul>{lines}</ul><p>Total paid: <b>{order['total']}</b></p><p>Estimated delivery: <b>{order['delivery_date']}</b></p>"
                    f"<p class=muted>Delivering to {html.escape(order['address'])}</p></div><a href=/>Continue shopping</a>")
            return self.send(200, page("Order " + oid, body, visitor, user))
        return self.send(404, page("Not found", "<p>Not found.</p>", visitor, user))

    def do_POST(self):
        path = urllib.parse.urlparse(self.path).path
        visitor, new = self.visitor()
        f = self.form()
        if path == "/cart/add" and f.get("product") in PRODUCTS:
            with lock:
                cart = carts.setdefault(visitor, {})
                cart[f["product"]] = cart.get(f["product"], 0) + max(1, min(6, int(f.get("qty") or 1)))
            return self.redirect("/cart", new_visitor=visitor if new else None)
        if path == "/cart/clear":
            with lock:
                carts.pop(visitor, None)
            return self.redirect("/cart")
        if path == "/signin":
            email = (f.get("email") or "").strip().lower()
            if email in ACCOUNTS and f.get("password") == ACCOUNTS[email][0]:
                token = secrets.token_hex(16)
                with lock:
                    sessions[token] = email
                nxt = f.get("next") or "/"
                if not nxt.startswith("/"):
                    nxt = "/"
                return self.redirect(nxt, f"bc_session={token}; Path=/; Max-Age=2592000; SameSite=Lax; HttpOnly", new_visitor=visitor if new else None)
            return self.redirect("/signin?error=1&next=" + urllib.parse.quote(f.get("next") or "/"))
        if path == "/checkout":
            if not self.user():
                return self.redirect("/signin?next=/checkout")
            with lock:
                checkouts[visitor] = {"address": f.get("address") or ACCOUNTS[self.user()][2],
                                      "shipping": f.get("shipping") if f.get("shipping") in SHIPPING else "standard"}
            return self.redirect("/pay")
        if path == "/pay":
            user = self.user()
            co = checkouts.get(visitor)
            if not user or not co or not carts.get(visitor):
                return self.redirect("/checkout")
            with lock:
                cart = carts.pop(visitor)
                subtotal = sum(q * PRODUCTS[pid]["price"] for pid, q in cart.items())
                ship_name, ship_cost, days = SHIPPING[co["shipping"]]
                oid = f"A-{next_order[0]}"
                next_order[0] += 1
                order = {"order_id": oid, "email": user, "address": co["address"], "shipping": ship_name,
                         "lines": [{"product": pid, "name": PRODUCTS[pid]["name"], "qty": q} for pid, q in cart.items()],
                         "total": money(subtotal + ship_cost),
                         "delivery_date": (date.today() + timedelta(days=days)).strftime("%a %-d %b"),
                         "at": time.strftime("%Y-%m-%dT%H:%M:%S")}
                orders.append(order)
                checkouts.pop(visitor, None)
            if log_dir:
                with (log_dir / "orders.jsonl").open("a") as fh:
                    fh.write(json.dumps(order, ensure_ascii=False) + "\n")
            return self.redirect("/order/" + oid)
        return self.send(404, b"not found", "text/plain")

    do_HEAD = do_GET


def main():
    global log_dir
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=8931)
    ap.add_argument("--log", default="")
    args = ap.parse_args()
    if args.log:
        log_dir = Path(args.log)
        log_dir.mkdir(parents=True, exist_ok=True)
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Shop)
    print(f"Bean & Co. on http://127.0.0.1:{args.port}/", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
