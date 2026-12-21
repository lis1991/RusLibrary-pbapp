#!/usr/bin/env python3
"""Генератор иконки задачи ruslibrary (128x128, градации серого под e-ink).

Продукты (пути относительно корня репо):
  - assets/icon.bmp и host/icon.bmp — BMP 8 бит, градации серого; его пакуют
    CI и `make package` рядом с бинарем (main.c грузит LoadBitmap() на EVT_INIT);
  - host/icon_bitmap.h — встроенный fallback: формат ibitmap inkview, как у
    системных иконок PocketBook: 4 бита/пиксель (16 градаций серого,
    0=чёрный..15=белый, старший ниббл — левый пиксель), scanline 64 байта;
    массив atsync_icon_data[] кладётся embedded_icon() сразу за struct ibitmap.

Источник арта: по умолчанию — программный рисунок «раскрытая книга».
Строки «текста» ложатся строго по наклону страниц: для каждой доли fx
(0 — корешок, 1 — внешний кант) верхний и нижний канты страницы
интерполируются линейно, строка проводится как четырёхугольник между
этими кантами — наклон не «на глаз», а геометрически. Если скрипту
передан путь к PNG — арт берётся из него (история: первая версия
генерировалась из favicon.png Author.Today).

Запуск из корня репо:  python3 scripts/make_icon_header.py [source.png]
"""
import re
import struct
import sys
from pathlib import Path

from PIL import Image, ImageDraw

ROOT = Path(__file__).resolve().parent.parent
S = 512  # холст рисования, даунскейл до 128 (сглаженные края)
OUT = 128

BLACK = 0
INK = 95          # «текст» строк
WHITE = 255
OUTLINE = 10      # толщина контура страниц на холсте 512

# Геометрия раскрытой книги (холст 512): канты страницы
SPINE_X = 256
SPINE_TOP = 150
SPINE_BOT = 402
OUTER_X = 60      # левая страница; правая зеркальна
OUTER_TOP = 120   # внешний кант выше корешкового — страница «подъём» к краю
OUTER_BOT = 372

# Строки: (fy — доля высоты страницы, fx2 — доля длины до внешнего канта)
# последняя строка короче — «абзац». fx1 — отступ от корешка.
FX1 = 0.12
LINES = [(0.16, 0.86), (0.36, 0.90), (0.56, 0.84), (0.76, 0.62)]
# правая страница: строки начинаются за лентой-закладкой (fx > её края)
RIBBON_X0, RIBBON_X1 = 284, 308   # полоса на правой странице
FX1_RIGHT = 0.40
LINE_T = 9                        # толщина строки на холсте


def lerp(a, b, t):
    return a + (b - a) * t


def page_point(fx, fy, left=True):
    """Точка на странице: fx (0 корешок..1 внешний кант), fy (0 верх..1 низ)."""
    x = SPINE_X - fx * (SPINE_X - OUTER_X) if left \
        else SPINE_X + fx * (SPINE_X - OUTER_X)
    top = lerp(SPINE_TOP, OUTER_TOP, fx)
    bot = lerp(SPINE_BOT, OUTER_BOT, fx)
    return x, lerp(top, bot, fy)


def draw_book():
    im = Image.new("L", (S, S), WHITE)
    d = ImageDraw.Draw(im)
    pages = [
        dict(quad=[(SPINE_X, SPINE_TOP), (OUTER_X, OUTER_TOP),
                   (OUTER_X, OUTER_BOT), (SPINE_X, SPINE_BOT)], left=True),
        dict(quad=[(SPINE_X, SPINE_TOP), (S - OUTER_X, OUTER_TOP),
                   (S - OUTER_X, OUTER_BOT), (SPINE_X, SPINE_BOT)], left=False),
    ]
    # заливка страниц, затем строки (по наклону), затем контур, затем лента
    for p in pages:
        d.polygon(p["quad"], fill=WHITE)
    for p in pages:
        fx1 = FX1 if p["left"] else FX1_RIGHT
        for fy, fx2 in LINES:
            x1, y1 = page_point(fx1, fy, p["left"])
            x2, y2 = page_point(fx2, fy, p["left"])
            d.polygon([(x1, y1 - LINE_T / 2), (x2, y2 - LINE_T / 2),
                       (x2, y2 + LINE_T / 2), (x1, y1 + LINE_T / 2)], fill=INK)
    for p in pages:
        d.line(p["quad"] + [p["quad"][0]], fill=BLACK, width=OUTLINE,
               joint="curve")
    d.line([(SPINE_X, SPINE_TOP - 4), (SPINE_X, SPINE_BOT + 4)],
           fill=BLACK, width=OUTLINE + 4)
    # лента-закладка: перекинута через верхний кант правой страницы,
    # вниз с V-вырезом; верх — выше канта, чтобы читался «перекид»
    top_edge_at = min(lerp(SPINE_TOP, OUTER_TOP,
                           (x - SPINE_X) / (SPINE_X - OUTER_X))
                      for x in (RIBBON_X0, RIBBON_X1))
    d.polygon([(RIBBON_X0, top_edge_at - 18), (RIBBON_X1, top_edge_at - 18),
               (RIBBON_X1, 316), (RIBBON_X0, 316)], fill=BLACK)
    d.polygon([(RIBBON_X0, 316), (RIBBON_X1, 316),
               ((RIBBON_X0 + RIBBON_X1) / 2, 286)], fill=WHITE)
    return im.resize((OUT, OUT), Image.LANCZOS)


def write_bmps(im):
    for rel in ("assets/icon.bmp", "host/icon.bmp"):
        path = ROOT / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        im.save(path)
        check_bmp(path)


def check_bmp(path):
    data = path.read_bytes()
    assert data[:2] == b"BM", path
    bpp = struct.unpack("<H", data[28:30])[0]
    w, h = struct.unpack("<ii", data[18:26])
    im = Image.open(path)
    assert (w, h) == (OUT, OUT) and bpp == 8 and im.mode == "L", \
        f"{path}: {w}x{h} {bpp}bpp {im.mode}"


def write_header(im):
    # 4 бита/пиксель: v>>4 (0=чёрный..15=белый), старший ниббл — левый пиксель
    px = im.load()
    data = bytearray()
    for y in range(OUT):
        row = bytearray()
        for x in range(0, OUT, 2):
            row.append((px[x, y] >> 4) << 4 | (px[x + 1, y] >> 4))
        assert len(row) == OUT // 2  # scanline 64
        data += row
    lines = [f"    {','.join(f'0x{b:02x}' for b in data[i:i + 16])},"
             for i in range(0, len(data), 16)]
    art = "раскрытая книга (scripts/make_icon_header.py)"
    header = (
        "/* Автогенерировано scripts/make_icon_header.py — НЕ править руками.\n"
        f" * Иконка «{art}», 128x128, 4 бита = 16 градаций серого,\n"
        " * 0=чёрный..15=белый, старший ниббл — левый пиксель: формат ibitmap\n"
        " * inkview, такой же, как у системных иконок PocketBook. */\n"
        "#ifndef ICON_BITMAP_H\n#define ICON_BITMAP_H\n"
        f"#define AT_ICON_W {OUT}\n#define AT_ICON_H {OUT}\n"
        "#define AT_ICON_DEPTH 4\n#define AT_ICON_SCANLINE 64\n"
        "static const unsigned char atsync_icon_data[] = {\n"
        + "\n".join(lines) + "\n};\n#endif /* ICON_BITMAP_H */\n")
    (ROOT / "host/icon_bitmap.h").write_text(header)
    # self-check: массив из заголовка совпадает с тем, что мы закодировали
    parsed = re.findall(r"0x([0-9a-f]{2})", header)
    assert [int(b, 16) for b in parsed] == list(data), "header round-trip"
    assert len(data) == 64 * OUT


def main():
    if len(sys.argv) > 1:  # арт из готового PNG (например, favicon.png)
        im = Image.open(sys.argv[1]).convert("L").resize((OUT, OUT),
                                                         Image.LANCZOS)
    else:
        im = draw_book()
    write_bmps(im)
    write_header(im)
    print("OK: assets/icon.bmp, host/icon.bmp, host/icon_bitmap.h",
          f"({im.size}, режим {im.mode})")


if __name__ == "__main__":
    main()
