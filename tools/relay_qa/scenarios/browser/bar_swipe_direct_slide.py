"""The bar swipe's tab switch is one sideways slide from one tab's page to the other's (Safari's and Chrome's bar
swipes, and what the swipe's own peek promises), never a detour through the chat list (BROW-071).

Found by the rc-3 UX review on d7aac2b422: swiping the capsule right on DHL put DHL down into Telegram's minimized strip,
left the chat list still for ~0.45 s, then raised DNS from the strip: ~1.4 s, read as «closed, then opened another».
The swipe is recorded (simctl) and every frame read (OCR): no frame may show the chat list (its «Чаты» title or the
tab bar's «Настройки»), and the page area must settle within 0.6 s of its first change (the drag itself moves only
the bar). A direct switch can still show a blank web view. Check the recording itself for the empty page and for
the destination at rest: the later live view could be fine even if the recording stopped halfway through the slide.
Still true afterwards: the same two tabs.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from _common import open_tabs, own_tabs, two_tabs  # noqa: E402

META = {
    "id": "browser/bar-swipe-direct-slide",
    "title": "Bar swipe: the other tab slides in directly, no chat list on the way",
    "spec": "docs/relay-browser-ui-v4.md",
    "flows": ["UI4-F1"],
    "run_on": {"size": ["default", "small", "large"]},   # phones: the iPad has no bottom bar
    "tags": ["browser", "regression"],
    "bugs": ["BROW-071"],
    "surfaces": ["relay-browser-", "relay-tab-"],
}

MAX_SWITCH = 0.6     # seconds from the page's first change to rest
MOVED = 6.0          # mean pixel difference (0–255) that counts as the page area changing
FPS = 30


def chat_list_words(q, texts):
    """The chat list's own words on a frame: the «Чаты» title at the top, the tab bar's labels at the bottom."""
    words = {q.L("Chats", "Чаты"), q.L("Settings", "Настройки"), q.L("Contacts", "Контакты")}
    return [t for t in texts if t.label.strip() in words and (t.cy < 130 or t.cy > q.screen_h - 120)]


def measure_pages(frames, width, height):
    """Keep the original page bounds and absolute differences, decoding a frame only once for both comparisons."""
    from PIL import Image, ImageChops, ImageStat
    with Image.open(frames[0][1]) as image:
        scale = image.width / float(width)
    box = tuple(int(v * scale) for v in (0, 110, width, height - 140))

    def page(path):
        with Image.open(path) as image:
            return image.convert("L").crop(box)

    def diff(a, b):
        return ImageStat.Stat(ImageChops.difference(a, b)).mean[0]

    first, last = page(frames[0][1]), page(frames[-1][1])
    for t, path in frames:
        region = page(path)
        # Both fixtures fill this area (DHL yellow, DNS product rows). Exclude the floating otter at the bottom.
        upper = region.crop((0, 0, region.width, 2 * region.height // 3))
        mean = ImageStat.Stat(upper).mean[0]
        yield t, diff(region, first), diff(region, last), mean >= 248 or mean <= 7


def switch_window(samples):
    start = end = None
    blanks = []
    for t, from_first, from_last, blank in samples:
        if start is None and from_first > MOVED:
            start = end = t
        if start is not None:
            if from_last > MOVED:
                end = t
            if blank:
                blanks.append(t)
    return start, end, blanks


def destination(texts):
    return any("RTX5070" in "".join(t.label.upper().split()) for t in texts)


def run(q):
    q.flow_begin("UI4-F1", "two tabs; swipe the bar right on DHL (recorded)")
    two_tabs(q)
    before = own_tabs(q)
    address = q.see(id="relay-browser-address", timeout=6)
    q.shot("dhl-before-swipe")

    def swipe():
        room = q.screen_w - address.cx - 8
        q.swipe("right", at=address, distance=min(0.45, room / q.screen_w), settle=2.0)
    frames = q.record("bar-swipe", swipe, fps=FPS)
    q.check(len(frames) >= 20, "the swipe was recorded (%d frames)" % len(frames))

    # The page area (between the status bar and the bottom bar) changes only once the switch starts.
    start, end, blanks = switch_window(measure_pages(frames, q.screen_w, q.screen_h))
    q.check(start is not None, "the page changed during the recording (the switch happened)")
    duration = (round((end - start) * FPS) + 1) / FPS
    q.log("SWITCH page area: first change %.2fs, at rest after %.2fs: %.2f s" % (start, end, duration))
    q.log("SWITCH blank frames: %d; tail %.2fs" % (len(blanks), frames[-1][0] - end))

    # Every frame from just before the switch to rest is read for the chat list.
    shown, final = [], None
    for t, path in frames:
        if t < start - 0.1 or t > end + 0.3:
            continue
        texts = q.frame_texts(path)
        if path == frames[-1][1]:
            final = texts
        found = chat_list_words(q, texts)
        if found:
            shown.append("%.2fs: %s" % (t, ", ".join("%r@%d" % (e.label, e.cy) for e in found)))
    q.log("SWITCH frames showing the chat list: %d" % len(shown))
    q.see("RTX 5070", ocr="only", timeout=8)
    q.see(id="relay-browser-address", timeout=4)
    q.shot("dns-after-swipe")
    q.check(not shown, "the switch passes through the chat list in %d frames (%s)" % (len(shown), "; ".join(shown[:4])))
    q.check(duration <= MAX_SWITCH, "the switch takes %.2f s from the page's first change to rest (at most %.1f s)"
            % (duration, MAX_SWITCH))
    q.check(not blanks, "the page is blank in %d recorded frames" % len(blanks))
    q.check(round((frames[-1][0] - end) * FPS) >= 4, "the recording includes the settled page after the slide")
    q.check(destination(final if final is not None else q.frame_texts(frames[-1][1])),
            "the last recorded frame shows the DNS product list")

    open_tabs(q)
    after = q.inventory("relay-tab-card")
    q.expect_delta(before, after, "relay-tab-card-yours", 0, "a swipe switches tabs; it opens or closes none")
    q.see(("DHL", "localhost"), type="Button", ocr=False)
    q.tap(id="relay-tab-overview-done")
