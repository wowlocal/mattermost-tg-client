"""The consent card points at the strip, not the island the strip replaced (rc-1 QA, final head 1bcf0ed232).

Found on 1bcf0ed232: with the strip on by default (owner's option C; the floating island is a debug fallback), the card
still says «…коснитесь островка вверху экрана, чтобы смотреть или взять управление» — there is no island to touch;
the agent's state is the call-bar strip at the top. (Like BROW-023, when the island replaced the chip.)

Original: the bot's «wants to use your browser» card shows its whole text in Russian (rc-1 QA; seam chat ↔ browser).

Found on a2f961a130 (Russian): «Agent Browser хочет пользоваться вашим браузером» — the body is cut after four lines:
«…То, что вы вводите в поля паролей, о…». The cut sentence is the one about passwords, the part a person most needs
before allowing. Costs one real-model turn; the scenario answers «Не разрешать» so the task ends at once.
"""
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "chat"))
from _chat_common import focus_composer, open_bot_dm  # noqa: E402

META = {
    "id": "browser/agent-consent-mentions-strip",
    "title": "Agent consent card names the strip, not the island",
    "spec": "docs/relay-ru-locale.md",
    "flows": ["RU-F7", "G1"],
    "tags": ["browser", "agent", "regression"],
    "bugs": ["BROW-060"],
}


def run(q):
    q.flow_begin("G1", "a bot task asks to use the browser")
    open_bot_dm(q)
    focus_composer(q)
    q.paste(q.L("Open http://127.0.0.1:8895/long.html and tell me its title. Do not click anything.",
                "Открой http://127.0.0.1:8895/long.html и скажи его заголовок. Ничего не нажимай."))
    q.tap(("Send", "Отправить"), exact=True)
    # The real model answers in 20–70 s before its open reaches the device; the card then waits up to the command's
    # 90 s deadline. Wait for it until just before that (60 s was too short on a slow turn: the card came at +65 s).
    q.see(id="relay-agent-card-allow", timeout=85)
    time.sleep(1)
    q.shot("consent")
    words = [e.label for e in q.screen() if e.w > 0 and ("островк" in (e.label or "") or "the island" in (e.label or ""))]
    q.check(not words, "the card does not send the person to an island that is no longer there: %r" % [w[:60] for w in words])
    q.tap(id="relay-agent-card-deny")
