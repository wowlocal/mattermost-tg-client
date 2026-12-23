"""A DM rating is stored on the post before the widget acknowledges it.

The application text is normal message Markdown. Only the application key, proposed
score and the person's choice are kept in the widget state. A vote cannot edit a
previous answer. The agent can handle an explicit correction with an ordinary
versioned state update.
"""
from __future__ import annotations

import hashlib
import json
import re


def _owner(user: str) -> str:
    return hashlib.sha256(("relay-rating-v1:" + user).encode()).hexdigest()[:24]


def _encode(state: dict) -> str:
    return json.dumps(state, ensure_ascii=False, separators=(",", ":"))


def prepare(rating: dict, user: str) -> dict:
    if not isinstance(rating, dict) or set(rating) - {"id", "suggested", "lang"}:
        raise ValueError("rating needs id, suggested (1 to 10) and optional lang (ru or en)")
    item, score, lang = rating.get("id"), rating.get("suggested"), rating.get("lang", "ru")
    if not isinstance(item, str) or not re.fullmatch(r"[a-zA-Z0-9._:-]{1,120}", item):
        raise ValueError("rating.id must be a stable item id, 1-120 letters, digits or ._:-")
    if type(score) is not int or not 1 <= score <= 10 or lang not in ("en", "ru") or not user:
        raise ValueError("rating requires a recipient, suggested from 1 to 10 and lang ru or en")
    return {"html": HTML, "allow_queries": True, "queries": {"mode": "chat", "accept": "^rate:([1-9]|10)$"},
            "chat_data": _encode({"_relay_rating": 1, "id": item, "suggested": score, "lang": lang, "for": _owner(user)})}


def state_of(widget: dict) -> dict | None:
    try:
        state = json.loads(widget.get("chat_data") or "")
    except (ValueError, TypeError):
        return None
    if isinstance(state, dict) and state.get("_relay_rating") == 1:
        return state
    return None


def save(worker, call: dict, state: dict) -> tuple[str | None, str | None, bool]:
    """Return the persisted score, an error code or whether to tell the agent about a new answer."""
    data = call.get("data")
    user = (call.get("from") or {}).get("id") or call.get("user_id")
    if not (call.get("post_id") and isinstance(data, str) and re.fullmatch("rate:([1-9]|10)", data)
            and isinstance(user, str) and user and state.get("for") == _owner(user)):
        return None, "not_allowed", False
    value = int(data[5:])
    original = state.get("id")
    widget = call["widget"]
    for attempt in range(2):
        if not original or state.get("id") != original or state.get("for") != _owner(user):
            return None, "stale", False
        if state.get("score") is not None:
            if state["score"] == value:
                return _encode({"score": value}), None, False
            return None, "already_answered", False
        stamp = widget.get("update_at")
        if type(stamp) is not int or stamp <= 0:
            return None, "stale", False
        changes = {"chat_data": _encode(dict(state, score=value))}
        result = worker._write_widget_state(call, changes, widget, call["_deadline"])
        if result == "ok":
            widget.update(changes)
            return _encode({"score": value}), None, True
        if result != "stale" or attempt:
            return None, result, False
        fresh = worker._read_widget_post(call["post_id"], call["_deadline"])
        if not fresh or not state_of(fresh):
            return None, "stale", False
        widget.update(fresh)
        state = state_of(fresh)
    return None, "stale", False


HTML = """<!doctype html><meta charset="utf-8"><style>
body{margin:12px 10px 24px;color:var(--tg-theme-text-color);font:16px system-ui}
#top{text-align:center;font-size:14px;color:var(--tg-theme-hint-color)}
#step{display:flex;align-items:center;justify-content:center;margin:10px 0}
button{color:inherit;border:1px solid var(--tg-theme-hint-color);background:transparent;font:600 20px system-ui;border-radius:12px;height:44px;width:50px}
b{font-size:24px;width:80px;text-align:center}
#save{font-size:16px;border:0;width:100%;background:var(--tg-theme-button-color,#2783df);color:var(--tg-theme-button-text-color,#fff)}
#info{text-align:center;font-size:14px;margin-top:6px}
</style><div id="top"></div><div id="step"><button id="minus">−</button><b id="score"></b><button id="plus">+</button></div>
<button id="save"></button><div id="info"></div>
<script>
var T=window.TelegramWidget,v=0,busy=false,stored=0,error=false;
function el(s){return document.getElementById(s)}
function render(){
 var st=JSON.parse(T.chatData||'{}'),ru=st.lang!=='en';stored=st.score||stored;v=stored||v||st.suggested||1;
 el('top').textContent=stored?(ru?'Оценка сохранена':'Rating saved'):(ru?'Твоя оценка':'Your rating');
 el('score').textContent=String(v);
 el('minus').disabled=!!stored||busy||v<=1;el('plus').disabled=!!stored||busy||v>=10;
 el('save').disabled=!!stored||busy;
 el('save').textContent=stored?'✓ '+stored+'/10':busy?(ru?'Сохраняем…':'Saving…'):(ru?'Отправить оценку':'Save rating');
 el('info').textContent=error&&!stored?(ru?'Не сохранено. Повтори отправку.':'Not saved. Try again.'):''
}
el('minus').onclick=function(){if(!stored&&!busy&&v>1){v--;render()}};
el('plus').onclick=function(){if(!stored&&!busy&&v<10){v++;render()}};
el('save').onclick=function(){
 if(busy||stored)return;busy=true;error=false;render();
 T.request('rate:'+v).then(function(r){busy=false;try{var o=typeof r==='string'?JSON.parse(r):r;if(o&&o.score===v)stored=v}catch(e){}error=!stored;render()},
 function(){busy=false;error=true;render()})
};
if(T){T.onEvent('chatDataChanged',render);render();T.ready()}
</script>"""
