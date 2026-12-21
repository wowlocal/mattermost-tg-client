"""relay_geocode — addresses to coordinates for location-aware widgets (docs/relay-location-widgets.md).

OpenStreetMap's Nominatim (no account, no key). Its usage policy is kept: a User-Agent naming the application, at
most one request per second, answers cached in the profile (``relay_browser/geocode_cache.json``, addresses only).
A bot uses it to give Home Screen list rows lat/lon (sort by distance on the phone) from addresses a page or the
person gives; it never invents coordinates for an address it did not find.
"""

from __future__ import annotations

import json
import re
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

from . import _schema
from . import hub

# MARK: geocoding (OSM Nominatim)

NOMINATIM = "https://nominatim.openstreetmap.org/search"
USER_AGENT = "RelayAgent/0.35 (+https://github.com/wowlocal; relay geocoder)"
MIN_INTERVAL = 1.1  # seconds between requests (Nominatim's policy: at most 1 per second)
MAX_QUERIES = 30
_lock = threading.Lock()
_cache_lock = threading.Lock()
_last_request = [0.0]
# Tests replace these.
_opener = urllib.request.urlopen
_sleep = time.sleep
_clock = time.monotonic


def _cache_file() -> Path | None:
    from . import screen_offers
    from . import _profile_home
    home = screen_offers._HOME or _profile_home()
    return Path(home) / "relay_browser" / "geocode_cache.json" if home is not None else None


def _load_cache() -> dict:
    f = _cache_file()
    try:
        if f is not None and f.exists():
            raw = json.loads(f.read_text())
            return raw if isinstance(raw, dict) else {}
    except Exception:
        pass
    return {}


def _save_cache(new: dict) -> None:
    """Adds this call's answers to the file as it is now (another call may have written meanwhile)."""
    f = _cache_file()
    if f is None or not new:
        return
    try:
        f.parent.mkdir(parents=True, exist_ok=True)
        with _cache_lock:
            cache = _load_cache()
            cache.update(new)
            # Newest 500 answers: addresses only, nothing about the person.
            items = list(cache.items())[-500:]
            tmp = f.with_suffix(".tmp")
            tmp.write_text(json.dumps(dict(items), ensure_ascii=False))
            tmp.replace(f)
    except Exception:
        pass


# The service refuses us (429 Too Many Requests, 403 blocked): stop the batch; asking more only extends the block.
REFUSED = (403, 429)


def _fetch(q: str, country: str | None) -> tuple[list | None, str | None]:
    params = {"format": "jsonv2", "limit": "3", "addressdetails": "0", "accept-language": "ru", "q": q}
    if country:
        params["countrycodes"] = country
    request = urllib.request.Request(NOMINATIM + "?" + urllib.parse.urlencode(params),
                                     headers={"User-Agent": USER_AGENT, "Accept": "application/json"})
    with _lock:
        wait = _last_request[0] + MIN_INTERVAL - _clock()
        if wait > 0:
            _sleep(wait)
        _last_request[0] = _clock()
        try:
            with _opener(request, timeout=10) as response:
                data = json.loads(response.read().decode("utf-8"))
        except urllib.error.HTTPError as e:
            if e.code in REFUSED:
                return None, f"refused:{e.code}"
            return None, f"geocoder error: HTTP {e.code}"
        except Exception as e:
            return None, f"geocoder unreachable: {type(e).__name__}"
    if not isinstance(data, list):
        return None, "geocoder answered something unexpected"
    return data, None


def _hit(item: dict) -> dict | None:
    try:
        lat, lon = round(float(item["lat"]), 6), round(float(item["lon"]), 6)
    except (KeyError, TypeError, ValueError):
        return None
    return {"lat": lat, "lon": lon, "display_name": item.get("display_name") or "",
            "type": item.get("type") or item.get("addresstype") or ""}


def geocode(queries, city: str | None = None, country: str | None = None) -> dict:
    queries = hub._json_arg(queries)
    if isinstance(queries, str):
        queries = [q for q in queries.split("\n") if q.strip()]
    if not isinstance(queries, list) or not queries:
        return {"ok": False, "error": "bad_args", "detail": "queries is a list of addresses (1 to 30)"}
    if len(queries) > MAX_QUERIES:
        return {"ok": False, "error": "bad_args", "detail": f"at most {MAX_QUERIES} addresses per call"}
    country = str(country or "").strip().lower() or None
    if country and not re.match(r"^[a-z]{2}(,[a-z]{2})*$", country):
        return {"ok": False, "error": "bad_args", "detail": "country is an ISO 3166-1 code such as by, ru, pl"}
    city = " ".join(str(city or "").split()) or None
    cache = _load_cache()
    results, new, stopped = [], {}, None
    for raw in queries:
        if stopped:
            results.append({"query": raw, "ok": False, "error": "not_tried",
                            "detail": f"not looked up: the geocoder refused the earlier request (HTTP {stopped})"})
            continue
        query = " ".join(str(raw or "").split())
        if not query:
            results.append({"query": raw, "ok": False, "error": "empty"})
            continue
        q = query if not city or city.lower() in query.lower() else f"{query}, {city}"
        key = f"{country or ''}|{q.lower()}"
        data = cache.get(key)
        if data is None:
            data, problem = _fetch(q, country)
            if problem and problem.startswith("refused:"):
                stopped = problem.split(":", 1)[1]
                results.append({"query": query, "ok": False, "error": "refused",
                                "detail": f"the geocoder refused the request (HTTP {stopped}): try again in a few minutes"})
                continue
            if problem:
                results.append({"query": query, "ok": False, "error": problem})
                continue
            cache[key] = new[key] = data
        hits = [h for h in (_hit(item) for item in data if isinstance(item, dict)) if h]
        if not hits:
            results.append({"query": query, "ok": False, "error": "not_found",
                            "detail": "nothing found: try the street and house number with the city, or a landmark nearby"})
            continue
        results.append(dict({"query": query, "ok": True}, **hits[0],
                            **({"candidates": hits[1:]} if len(hits) > 1 else {})))
    _save_cache(new)
    found = sum(1 for r in results if r.get("ok"))
    out = {"ok": found > 0, "found": found, "of": len(results), "results": results,
           "source": "© OpenStreetMap contributors (Nominatim)"}
    if found >= 2:
        out["next"] = ("For «the nearest of these» they will keep coming back to: a Home Screen list with rows {id, "
                       "label, detail, lat, lon, link}, bind {sort: distance, show: [distance, walk]} and, when they "
                       "tick places off, action {type: toggle, key: done, label} with bind.filter {done: false} "
                       "(relay_home_widget_post template list). Offer it once first (screen_offer, where: home, "
                       "source «геопозиция телефона»), unless they asked for the widget.")
    if stopped:
        out["error"] = "refused"
        out["detail"] = (f"OpenStreetMap's geocoder refused us (HTTP {stopped}) and the rest were not tried: wait a few "
                         "minutes and call again with the addresses marked not_tried (the found ones are cached)")
    if found < len(results):
        out["note"] = ("Some addresses were not found: ask the person or check the place's page; never make up "
                       "coordinates. Check that each display_name is the right city before using it.")
    return out


def relay_geocode(args: dict, **_kw):
    args = dict(args or {})
    return json.dumps(geocode(args.get("queries") or args.get("addresses") or args.get("query"), args.get("city"),
                              args.get("country")), ensure_ascii=False)


SCHEMAS = {
    "relay_geocode": _schema(
        "relay_geocode",
        "Look up coordinates (lat, lon) for addresses or place names with OpenStreetMap (free, no account): use it to "
        "give Home Screen list rows lat/lon (the phone sorts them by distance: «ближайшая точка») or to place things a "
        "person names. Up to 30 per call, about one "
        "second each the first time (cached after). Returns per address {query, ok, lat, lon, display_name, type, "
        "candidates?} or ok: false; never make up coordinates for one that was not found.",
        {"queries": {"type": "array", "items": {"type": "string"}, "description": "Addresses or place names, e.g. «пр. Независимости 18, Минск»"},
         "city": {"type": "string", "description": "Added to every address that does not name it (e.g. Минск)"},
         "country": {"type": "string", "description": "ISO country code(s) to search in, e.g. by"}},
        ["queries"]),
}


def register(ctx) -> None:
    ctx.register_tool(name="relay_geocode", toolset="relay_apps", schema=SCHEMAS["relay_geocode"], handler=relay_geocode, emoji="📍")
