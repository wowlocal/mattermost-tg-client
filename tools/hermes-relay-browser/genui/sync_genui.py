#!/usr/bin/env python3
"""Builds the Relay agents' GenUI layer from genui-principles (docs/relay-inline-widgets.md, "GenUI integration").
genui-principles is only read: its principles change only by a human, so nothing here is hand-copied prose that could
drift from it. Run after the oracle changes, then commit the two outputs:

    python3 tools/hermes-relay-browser/genui/sync_genui.py [--oracle ~/Developer/genui-principles] [--commit SHA] [--check]

Inputs (from the oracle checkout): oracle/taxonomy.yaml (turn type → default presentation), the generated
dist/skills/genui-oracle/SKILL.md (version and the "Главное" list of key rules, one line each) and dist/AGENTS.md
(every rule and anti-pattern).

Outputs:
- relay_browser/genui_guide.json: the always-on guide the plugin adds to every Relay turn (relay_client.py), with the
  oracle's version, commit and input hashes. Its text maps each turn type to the Relay template that draws the
  oracle's presentation (PATTERN_TEMPLATE below, the one Relay-specific table), quotes the key rules by id and title,
  and adds the Relay mechanics (how to call the tool, the screen offer). Kept under GUIDE_MAX_BYTES.
- skills/relay/references/genui.md: the full rule set for the `relay` skill (loaded on demand), with the same mapping.

--check exits 1 when the outputs differ from what the oracle gives now (CI / before a release).
"""
import argparse, hashlib, json, os, re, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))
PLUGIN = os.path.dirname(HERE)
GUIDE = os.path.join(PLUGIN, "relay_browser", "genui_guide.json")
REFERENCE = os.path.join(PLUGIN, "skills", "relay", "references", "genui.md")
GUIDE_MAX_BYTES = 2150  # UTF-8 bytes of the always-on text (Cyrillic rule titles take 2 bytes a letter)

# The oracle's presentation patterns (taxonomy.yaml patterns) → the Relay template that draws each. The only table
# here that is ours: it says how Relay renders the oracle's vocabulary.
PATTERN_TEMPLATE = {
    "none": "text", "quick-replies": "quick_replies", "choice": "choice", "contextual-input": "text",
    "form": "text", "confirm": "confirm", "receipt": "receipt", "status": "status", "error": "error",
    "object-card": "details", "list": "list", "compare": "compare", "chart": "chart", "handoff": "details+link",
}
# Relay adds the screen offer to the proactive turn type (the owner's rule; taxonomy.yaml is the human's to change,
# so this is an extension here, written up in docs/relay-inline-widgets.md as a note for the oracle).
RELAY_EXTRA = {"proactive": ["proactive", "screen_offer"]}
# The key rules quoted always-on (ids from the oracle's "Главное" list; their titles come from the oracle).
KEY_RULES = ["ACT-1", "ACT-2", "ASK-1", "TRUST-1", "FAIL-1", "CARE-1"]  # FORM-2: the turn map says text only

RELAY_MECHANICS = (
    "Card: tool_call relay_widget_template {{intent, data, caption}} (no describe). Reply only what the card lacks "
    "(source, caveat) in one line; never its rows or caption; not a bare [SILENT]. No markdown tables. "
    "«Текстом»/«карточкой» wins. Russian: «ты», «Хаб».\n"
    "Records with links or places (routes, addresses, hours) → one list: all rows, link {{url, open}} per row, group "
    "for sections; it pages «Ещё N» itself. Text only for 1-3 or when asked.\n"
    "Guessing (a reminder's time)? Ask: quick_replies {{question, options: [\"…\"]}}; a usual default ("
    "price in $) is no guess. A message to others: relay_message_send (it draws the card and asks).\n"
    "Screen offer: they keep checking it and it can stay current (a rate, a countdown, a job, nearest X) → once per "
    "topic, screen_offer {{preview: {{title, value}}, source}}; it follows your reply; «не надо» is final.")


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def load_yaml(text):
    try:
        import yaml
        return yaml.safe_load(text)
    except ImportError:
        out = subprocess.run(["uv", "run", "-q", "--no-project", "--with", "pyyaml", "python", "-c",
                              "import sys,yaml,json;print(json.dumps(yaml.safe_load(sys.stdin.read())))"],
                             input=text, capture_output=True, text=True, check=True)
        return json.loads(out.stdout)


def from_commit(oracle, commit):
    """The oracle's inputs as committed (git archive into a temporary folder): never its uncommitted files."""
    import tempfile
    tmp = tempfile.mkdtemp(prefix="genui-oracle-")
    archive = subprocess.run(["git", "-C", oracle, "archive", commit, "oracle", "dist"], capture_output=True, check=True)
    subprocess.run(["tar", "-x", "-C", tmp], input=archive.stdout, check=True)
    return tmp


def oracle_inputs(oracle, commit=None):
    paths = {"taxonomy": os.path.join(oracle, "oracle", "taxonomy.yaml"),
             "skill": os.path.join(oracle, "dist", "skills", "genui-oracle", "SKILL.md"),
             "agents": os.path.join(oracle, "dist", "AGENTS.md")}
    texts = {k: read(p) for k, p in paths.items()}
    if commit:
        return texts, commit, False
    try:
        commit = subprocess.run(["git", "-C", oracle, "rev-parse", "--short", "HEAD"], capture_output=True,
                                text=True, check=True).stdout.strip()
        dirty = bool(subprocess.run(["git", "-C", oracle, "status", "--porcelain", "--", "oracle", "dist"],
                                    capture_output=True, text=True).stdout.strip())
    except Exception:
        commit, dirty = "unknown", None
    return texts, commit, dirty


def key_rules(skill_text):
    rules = dict(re.findall(r"^- \[([A-Z]+-\d+)\] (.+)$", skill_text, flags=re.M))
    missing = [r for r in KEY_RULES if r not in rules]
    if missing:
        raise SystemExit(f"the oracle's key-rule list has no {missing}: update KEY_RULES")
    return rules


def version_of(skill_text):
    m = re.search(r"версия ([\d.]+)", skill_text)
    return m.group(1) if m else "?"


def turn_map(taxonomy):
    """[(templates, [turn types])] in the taxonomy's order, turn types with the same templates grouped."""
    groups, order = {}, []
    for t in taxonomy["turn_types"]:
        templates = []
        for p in t.get("default_ui") or []:
            name = PATTERN_TEMPLATE.get(p)
            if name is None:
                raise SystemExit(f"pattern {p!r} of turn type {t['id']} has no Relay template: update PATTERN_TEMPLATE")
            if name not in templates:
                templates.append(name)
        templates += [x for x in RELAY_EXTRA.get(t["id"], []) if x not in templates]
        key = tuple(templates)
        if key not in groups:
            groups[key] = []
            order.append(key)
        groups[key].append(t["id"])
    return [(list(k), groups[k]) for k in order]


def guide_text(version, rules, mapping):
    lines = [f"[Relay GenUI · oracle {version}] Answer by turn type → presentation:"]
    parts = []
    for templates, types in mapping:
        right = "text only" if templates == ["text"] else " | ".join(templates)
        parts.append(f"{'/'.join(types)} → {right}")
    lines.append("; ".join(parts) + ".")
    lines.append("Must: " + " · ".join(f"[{r}] {rules[r]}" for r in KEY_RULES))
    lines.append(RELAY_MECHANICS.format())
    return "\n".join(lines)


def reference_text(version, commit, mapping, agents_text):
    body = re.sub(r" \(обоснование: [^)]*\)", "", agents_text)
    body = re.sub(r"^# .*\n", "", body, count=1)
    body = body.replace("Сгенерировано из `oracle/principles.yaml` — не редактировать вручную. ", "")
    table = "\n".join(f"| {', '.join(types)} | {', '.join('`' + t + '`' if t != 'text' else 'text' for t in templates)} |"
                      for templates, types in mapping)
    patterns = "\n".join(f"| `{p}` | {('`' + t + '`') if t != 'text' else 'text'} |" for p, t in PATTERN_TEMPLATE.items())
    return f"""# GenUI: text or a card (genui-principles oracle {version})

Generated by `tools/hermes-relay-browser/genui/sync_genui.py` from genui-principles ({commit}); do not edit by hand.
The short version of this is beside every Relay turn; read this when a turn is not obvious or you design a card.

## In Relay

Every card is `relay_widget_template(intent, data, caption)`: `intent` is the turn type (or the template name), the
data is filled from your tools, the caption is your answer or conclusion in one sentence. Then reply in one short
line with what the card does not say. Custom HTML (`relay_widget_post`) only when no template fits.

| Turn type | Relay template |
| --- | --- |
{table}

| Oracle pattern | Relay template |
| --- | --- |
{patterns}

`screen_offer` is Relay's own addition to `proactive`: when the person will keep checking something (a rate or a
price, a delivery, a countdown, a running job, a score), offer once per topic to put it on their screen (a Hub tile or a
Home Screen widget). Never silently, never for a one-off answer; «Не надо» is remembered and the tool refuses a second
offer in the topic. On «Добавить на экран» post it (`relay_hub_post` with an end, or `relay_home_widget_post`) and
confirm with a receipt.

Confirmations: only before money, sending something to other people, or anything that cannot be undone (ACT-2); small
reversible things are done at once with a receipt. A confirm card is the only confirmation in Relay chats: post it,
end the turn, act on `act:confirm`.

## The oracle's rules

{body.strip()}
"""


def build(oracle, commit=None):
    if commit:
        commit = subprocess.run(["git", "-C", oracle, "rev-parse", "--short", commit], capture_output=True, text=True,
                                check=True).stdout.strip()
        texts, commit, dirty = oracle_inputs(from_commit(oracle, commit), commit)
    else:
        texts, commit, dirty = oracle_inputs(oracle)
    taxonomy = load_yaml(texts["taxonomy"])
    version = version_of(texts["skill"])
    rules = key_rules(texts["skill"])
    mapping = turn_map(taxonomy)
    text = guide_text(version, rules, mapping)
    size = len(text.encode("utf-8"))
    if size > GUIDE_MAX_BYTES:
        raise SystemExit(f"the always-on guide is {size} bytes, over {GUIDE_MAX_BYTES}: trim KEY_RULES or the mechanics")
    guide = {"oracle_version": version, "oracle_commit": commit, "oracle_dirty": dirty,
             "inputs_sha256": {k: hashlib.sha256(v.encode()).hexdigest()[:16] for k, v in texts.items()},
             "bytes": size, "chars": len(text), "key_rules": KEY_RULES,
             "turn_types": {t: tpls for tpls, types in mapping for t in types}, "text": text}
    return guide, reference_text(version, commit, mapping, texts["agents"])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--oracle", default=os.path.expanduser("~/Developer/genui-principles"))
    ap.add_argument("--check", action="store_true")
    ap.add_argument("--commit", help="build from this commit of the oracle (git archive), not its working tree; use it "
                                     "when the checkout has uncommitted changes in oracle/ or dist/")
    a = ap.parse_args()
    guide, ref = build(a.oracle, a.commit)
    if guide["oracle_dirty"]:
        sys.exit("the oracle checkout has uncommitted changes in oracle/ or dist/: pass --commit <sha> (its last "
                 "commit) so the guide is built from committed principles")
    guide_json = json.dumps(guide, ensure_ascii=False, indent=1) + "\n"
    if a.check:
        same = os.path.exists(GUIDE) and json.loads(read(GUIDE))["text"] == guide["text"] and \
            os.path.exists(REFERENCE) and read(REFERENCE) == ref
        print("up to date" if same else "out of date: run sync_genui.py")
        sys.exit(0 if same else 1)
    with open(GUIDE, "w", encoding="utf-8") as f:
        f.write(guide_json)
    with open(REFERENCE, "w", encoding="utf-8") as f:
        f.write(ref)
    print(f"oracle {guide['oracle_version']} ({guide['oracle_commit']}{', dirty' if guide['oracle_dirty'] else ''}): "
          f"guide {guide['bytes']} bytes / {guide['chars']} chars, reference {len(ref.encode())} bytes")
    print(guide["text"])


if __name__ == "__main__":
    main()
