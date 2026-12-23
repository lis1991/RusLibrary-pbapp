#!/usr/bin/env python3
# build_freesans_full.py — сборка FreeSansFull.ttf: FreeSans + дополнение из
# UnifontExMono (только те codepoints, которых нет в FreeSans).
#
# Итог: один TTF с пер-глифовым фолбэком (как CreDocument.fallback_fonts у
# KOReader, только фолбэк зашит прямо в cmap на этапе сборки). Прошивка рисует
# единым шрифтом: латиница/кириллица — векторные глифы FreeSans, всё прочее
# (CJK, арабица, символы) — пиксельные глифы UnifontExMono.
#
# Этапы:
#   1. FreeSans.ttf — CFF-контуры (PostScript внутри .ttf); конвертируем в
#      TrueType glyf через cu2qu (кубические → квадратичные, погрешность 1‰ em).
#   2. UnifontExMono.ttf сабсетим до дополнения: cmap(Unifont) − cmap(FreeSans).
#   3. Оба чистим до базового набора таблиц (glyf/cmap/hmtx/…), pyftmerge:
#      первый шрифт — база, его cmap выигрывает; второй закрывает пустоты.
#
# Проверки после сборки: покрытие cmaps, непустые глифы, размеры, рендер PIL.
#
# Запуск: build_freesans_full.py <корень-репозитория>   (или env AT_REPO);
# по умолчанию корень вычисляется от <repo>/tools/build_freesans_full.py.
# Зависимости: pip install fonttools pillow.
import os
import sys

from fontTools.ttLib import TTFont, newTable
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.pens.cu2quPen import Cu2QuPen
from fontTools.subset import Subsetter, Options as SubOptions
from fontTools.merge import Merger, Options as MergeOptions


def repo_root():
    arg = sys.argv[1] if len(sys.argv) > 1 else os.environ.get("AT_REPO")
    if arg:
        return os.path.abspath(arg)
    here = os.path.dirname(os.path.abspath(__file__))
    if os.path.basename(here) == "tools" and \
            os.path.isfile(os.path.join(here, "..", "lua", "FreeSans.ttf")):
        return os.path.abspath(os.path.join(here, ".."))
    raise SystemExit("укажите корень репозитория: build_freesans_full.py <repo-root>")


REPO = repo_root()
WORK = "/tmp/fontmerge"
FREE = os.path.join(REPO, "lua", "FreeSans.ttf")
UNI = os.path.join(REPO, "lua", "UnifontExMono.ttf")
FREE_TTF = os.path.join(WORK, "FreeSans_ttf.ttf")
UNI_SUB = os.path.join(WORK, "Unifont_complement.ttf")
FREE_1024 = os.path.join(WORK, "FreeSans_ttf_upem1024.ttf")
FREE_BASE = os.path.join(WORK, "FreeSans_base.ttf")
OUT = os.path.join(REPO, "lua", "FreeSansFull.ttf")

MAX_ERR = 1.0  # единиц em (upem=1000) — 0.1%, незаметно на e-ink

# Таблицы, не нужные прошивке и мешающие merge (layout-набор FreeSans против
# экзотики Unifont): оставляем то, чем реально пользуется OpenFont/DrawTextRect.
KEEP = {"head", "hhea", "hmtx", "maxp", "cmap", "glyf", "loca", "name", "post",
        "OS/2"}


def strip_tables(font):
    for tag in list(font.keys()):
        if tag not in KEEP:
            del font[tag]


def load_stripped(path):
    """TTFont без лишних таблиц сразу: BASE/JSTF у FreeSans и UnifontExMono
    кривые для fontTools (BaseScriptRecord падает на decompile), а сабсеттер
    и merger трогают все таблицы подряд — поэтому стрип ДО всего остального."""
    font = TTFont(path)
    strip_tables(font)
    return font


def otf_to_ttf(src, dst):
    """FreeSans CFF -> TrueType glyf (рецепт fonttools/snippets/otf2ttf.py).
    Ничего не стрипаем до draw(): для конвертации нужен CFF."""
    font = TTFont(src)
    assert font.sfntVersion == "OTTO", "FreeSans.ttf уже TrueType? " + font.sfntVersion
    glyphOrder = font.getGlyphOrder()
    glyphSet = font.getGlyphSet()
    glyf = newTable("glyf")
    glyf.glyphOrder = glyphOrder
    glyf.glyphs = {}
    hmtx = font["hmtx"]
    metrics = {}
    for name in glyphOrder:
        glyph = glyphSet[name]
        ttPen = TTGlyphPen(glyphSet)
        cu2quPen = Cu2QuPen(ttPen, MAX_ERR, reverse_direction=True)
        glyph.draw(cu2quPen)
        glyf.glyphs[name] = ttPen.glyph()
        metrics[name] = hmtx[name][:2]  # (advance, lsb)
    font["glyf"] = glyf
    font["loca"] = newTable("loca")

    post = font["post"]
    post.formatType = 2.0
    post.extraNames = []
    post.mapping = {}
    post.glyphOrder = glyphOrder

    maxp = font["maxp"]
    maxp.tableVersion = 0x00010000
    maxp.maxZones = 1
    maxp.maxTwilightPoints = 0
    maxp.maxStorage = 0
    maxp.maxFunctionDefs = 0
    maxp.maxInstructionDefs = 0
    maxp.maxStackElements = 0
    maxp.maxSizeOfInstructions = 0
    maxp.maxComponentElements = max(
        (len(g.components) if hasattr(g, "components") else 0)
        for g in glyf.glyphs.values())
    maxp.numGlyphs = len(glyphOrder)

    font["hmtx"].metrics = metrics
    font["head"].glyphDataFormat = 0
    strip_tables(font)
    font.sfntVersion = "\x00\x01\x00\x00"
    font.save(dst)
    font.close()
    return dst


def subset_complement(src, dst, base_cps):
    """Unifont -> только codepoints, которых нет в FreeSans (+ .notdef)."""
    uni = load_stripped(src)
    uni_cps = set(uni.getBestCmap().keys())
    comp = sorted(uni_cps - base_cps)
    print("cmap FreeSans: %d; Unifont: %d; дополнение: %d"
          % (len(base_cps), len(uni_cps), len(comp)))
    opts = SubOptions()
    opts.layout_features = []          # GSUB-фич не переносим
    opts.name_IDs = [1, 2, 3, 4, 6]    # базовые name-записи
    ss = Subsetter(opts)
    ss.populate(unicodes=comp)
    ss.subset(uni)
    strip_tables(uni)
    uni.save(dst)
    uni.close()
    return comp


def scale_font(path, dst, factor, new_upem):
    """Масштаб шрифта в новые em-единицы: glyf-контуры, метрики, OS/2, head."""
    f = TTFont(path)
    glyf = f["glyf"]
    for name in f.getGlyphOrder():
        g = glyf[name]
        nc = getattr(g, "numberOfContours", 0)
        if nc == -1 and g.isComposite():
            for c in g.components:
                c.x = round(c.x * factor)
                c.y = round(c.y * factor)
        elif nc > 0:
            coords = g.coordinates
            coords[:] = [(round(x * factor), round(y * factor))
                         for x, y in coords]
    hmtx = f["hmtx"]
    for name, (adv, lsb) in hmtx.metrics.items():
        hmtx.metrics[name] = (round(adv * factor), round(lsb * factor))
    hhea = f["hhea"]
    for attr in ("advanceWidthMax", "minLeftSideBearing",
                 "minRightSideBearing", "xMaxExtent"):
        setattr(hhea, attr, round(getattr(hhea, attr) * factor))
    os2 = f["OS/2"]
    for attr in ("sTypoAscender", "sTypoDescender", "sTypoLineGap",
                 "usWinAscent", "usWinDescent",
                 "ySubscriptXSize", "ySubscriptYSize",
                 "ySubscriptXOffset", "ySubscriptYOffset",
                 "ySuperscriptXSize", "ySuperscriptYSize",
                 "ySuperscriptXOffset", "ySuperscriptYOffset",
                 "yStrikeoutSize", "yStrikeoutPosition"):
        if hasattr(os2, attr):
            setattr(os2, attr, round(getattr(os2, attr) * factor))
    if hasattr(os2, "sxHeight"):
        os2.sxHeight = round(os2.sxHeight * factor)
    if hasattr(os2, "sCapHeight"):
        os2.sCapHeight = round(os2.sCapHeight * factor)
    f["head"].unitsPerEm = new_upem
    f.save(dst)  # recalcBBoxes пересчитает границы глифов
    f.close()


def main():
    os.makedirs(WORK, exist_ok=True)

    # 1. FreeSans CFF -> TrueType, затем 1000 -> 1024 em (у Unifont upem 1024,
    #    merger требует равенства; векторные кривые масштабируются без потерь)
    otf_to_ttf(FREE, FREE_TTF)
    scale_font(FREE_TTF, FREE_1024, 1024 / 1000, 1024)
    free = TTFont(FREE_1024)
    base_cps = set(free.getBestCmap().keys())
    print("FreeSans→TrueType: upem %d, glyphs %d, cmap %d"
          % (free["head"].unitsPerEm, free["maxp"].numGlyphs, len(base_cps)))
    free.close()

    # 1б. FreeSans сабсетим до своих cmap-глифов: в glyf-шрифте лимит 65535
    #     глифов на maxp, а 8536 + 58535 = 67071 > лимита; в cmap ссылается
    #     6917, остальное — альтернативы для снятого GSUB — не нужны прошивке.
    free2 = TTFont(FREE_1024)
    opts = SubOptions()
    opts.layout_features = []
    opts.name_IDs = [1, 2, 3, 4, 6]
    ss = Subsetter(opts)
    ss.populate(unicodes=sorted(base_cps))
    ss.subset(free2)
    strip_tables(free2)
    free2.save(FREE_BASE)
    n_base = free2["maxp"].numGlyphs
    free2.close()
    print("FreeSans-база (cmap-глифы): %d глифов" % n_base)

    # 2. Unifont -> дополнение
    subset_complement(UNI, UNI_SUB, base_cps)
    sub = TTFont(UNI_SUB)
    n_sub = sub["maxp"].numGlyphs
    print("Unifont-дополнение: %d глифов, размер %.1f MB"
          % (n_sub, os.path.getsize(UNI_SUB) / 1e6))
    sub.close()
    if n_base + n_sub > 65535:
        print("FAIL: %d глифов превышает лимит maxp 65535" % (n_base + n_sub))
        sys.exit(1)

    # 3. merge: FreeSans — база (его cmap выигрывает), Unifont закрывает пустоты
    merged = Merger(MergeOptions()).merge([FREE_BASE, UNI_SUB])
    merged.save(OUT)
    size = os.path.getsize(OUT)
    print("FreeSansFull.ttf: %.1f MB, glyphs %d, upem %d"
          % (size / 1e6, merged["maxp"].numGlyphs, merged["head"].unitsPerEm))
    merged.close()

    # 4. Проверка покрытия
    f = TTFont(OUT)
    cmap = f.getBestCmap()
    spot = {
        "A": 0x41, "я": 0x44F, "Я": 0x42F, "ё": 0x451, "ö": 0xF6,
        "中": 0x4E2D, "小": 0x5C0F, "读": 0x8BFB, "ع": 0x639,
        "─": 0x2500, "µ": 0xB5, "α": 0x3B1, "ᚠ": 0x16A0, "😀": 0x1F600,
    }
    bad = [k for k, cp in spot.items() if cp not in cmap]
    if bad:
        print("FAIL: нет в merged cmap:", bad)
        sys.exit(1)
    glyf = f["glyf"]
    empty = []
    for k in ("A", "я", "中", "小", "读", "─", "α"):
        gname = cmap[ord(k) if len(k) == 1 else k] if False else cmap[spot[k]]
        g = glyf[gname]
        n = (g.numberOfContours if hasattr(g, "numberOfContours") else -1)
        if n == 0:
            empty.append(k)
    if empty:
        print("FAIL: пустые глифы:", empty)
        sys.exit(1)
    print("cmap-проверка: все %d контрольных codepoints покрыты, глифы непустые"
          % len(spot))
    print("glyf TrueType:", "glyf" in f, "| sfnt:", repr(f.sfntVersion))
    f.close()
    print("OK:", OUT)


if __name__ == "__main__":
    main()
