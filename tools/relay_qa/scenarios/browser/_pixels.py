"""Colours on the screenshot, for what neither the tree nor OCR can tell (a panel's colour). Files starting with _ are
not scenarios."""
import struct
import zlib


class Pixels:
    """A decoded screenshot (8-bit RGB/RGBA PNG, no interlace), addressed in points like the tree."""

    def __init__(self, png, width_pt, upto_pt=None):
        pos, chunks, w, h, bpp = 8, [], 0, 0, 4
        while pos < len(png):
            n = struct.unpack(">I", png[pos:pos + 4])[0]
            kind = png[pos + 4:pos + 8]
            data = png[pos + 8:pos + 8 + n]
            if kind == b"IHDR":
                w, h, _depth, ctype = struct.unpack(">IIBB", data[:10])
                bpp = 4 if ctype == 6 else 3
            elif kind == b"IDAT":
                chunks.append(data)
            pos += 12 + n
        self.w, self.h, self.bpp = w, h, bpp
        self.scale = w / float(width_pt)
        raw = zlib.decompress(b"".join(chunks))
        stride = w * bpp
        last = h - 1 if upto_pt is None else min(h - 1, int(upto_pt * self.scale) + 2)
        prev = bytearray(stride)
        self.rows = []
        for row in range(last + 1):
            off = row * (stride + 1)
            f = raw[off]
            cur = bytearray(raw[off + 1:off + 1 + stride])
            if f == 1:
                for i in range(bpp, stride):
                    cur[i] = (cur[i] + cur[i - bpp]) & 255
            elif f == 2:
                cur = bytearray((x + y) & 255 for x, y in zip(cur, prev))
            elif f == 3:
                for i in range(stride):
                    a = cur[i - bpp] if i >= bpp else 0
                    cur[i] = (cur[i] + (a + prev[i]) // 2) & 255
            elif f == 4:
                for i in range(stride):
                    a = cur[i - bpp] if i >= bpp else 0
                    b = prev[i]
                    c = prev[i - bpp] if i >= bpp else 0
                    p = a + b - c
                    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                    cur[i] = (cur[i] + (a if pa <= pb and pa <= pc else (b if pb <= pc else c))) & 255
            self.rows.append(bytes(cur))
            prev = cur

    def rgb(self, x_pt, y_pt):
        x = min(self.w - 1, max(0, int(x_pt * self.scale)))
        y = min(len(self.rows) - 1, max(0, int(y_pt * self.scale)))
        i = x * self.bpp
        r = self.rows[y]
        return r[i], r[i + 1], r[i + 2]

    def luma(self, x_pt, y_pt):
        """0 (black) … 1 (white), Rec. 601."""
        r, g, b = self.rgb(x_pt, y_pt)
        return (0.299 * r + 0.587 * g + 0.114 * b) / 255.0


def pixels(q, upto_pt=None):
    """The screen as it is now, in points (the tree's)."""
    q.screen()
    return Pixels(q.d.png(), q.screen_w, upto_pt)
