#!/usr/bin/env python3
"""opds_test_server.py — виртуальный OPDS-сервер для сквозных тестов.

Один и тот же корпус книг (8 русских классиков) отдан в двух форматах:
OPDS 1.2 (Atom) и OPDS 2.0 (JSON, RWPM) — партнёр для
tests/opds_e2e_test.lua: Lua-модуль Rus.Library ходит по нему как по
настоящему каталогу (root → разделы → пагинация → поиск → скачивание),
при этом оба формата ведут к одинаковому содержимому.

Эндпойнты:
  /health                  — liveness («opds-test-server»)
  /opensearch.xml          — OpenSearch Description (шаблон поиска)
  /opds1/root.xml          — навигационный фид OPDS 1; поиск — и шаблон,
                             и Description; facet-линк в entry (не должен
                             попасть ни в навигацию, ни в файлы)
  /opds1/root2.xml         — поиск только через OpenSearch Description
  /opds1/new.xml           — acquisition-фид: обложки rel-ссылками,
                             borrow + indirectAcquisition (OPDS 1.2),
                             pdf без rel, thumbnail без cover
  /opds1/all.xml|all-2.xml — пагинация next/previous/first/last/up
  /opds1/search.atom?q=    — поиск по названию и автору
  /opds2/root.json         — OPDS 2: navigation + groups (nav и publications)
  /opds2/new.json          — публикации: обложки images (RWPM §2.3),
                             borrow + properties.indirectAcquisition,
                             манифест-ссылка (opds-publication+json)
  /opds2/books.json|-2.json — пагинация next/previous/first/last
  /opds2/search.json?q=    — поиск
  /edge1…/edge9            — краевые случаи: нет Content-Type (Atom/JSON),
                             BOM, редирект 302, 401, 500, пустое и битое
                             тело
  /books/N.<ext>, /covers/N[_thumb].png — «файлы книг» и обложки

Запуск: python3 tests/opds_test_server.py [--port 8899]
"""

import argparse
import json
import re
import struct
import urllib.parse
import xml.sax.saxutils as sx
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TS = "2026-12-29T10:00:00Z"

BOOKS = [
    {"id": 1, "title": "Война и мир", "author": "Лев Толстой",
     "ann": "<p>Роман-эпопея о войне 1812 года.<br/>Классика.</p>",
     "formats": [("epub", "application/epub+zip"),
                 ("fb2", "application/fb2+zip"),
                 ("pdf", "application/pdf")]},
    {"id": 2, "title": "Преступление и наказание", "author": "Фёдор Достоевский",
     "ann": "<p>Роман в шести частях. &#171;Классика&#187;</p>",
     "formats": [("epub", "application/epub+zip"),
                 ("fb2", "application/fb2+zip")]},
    {"id": 3, "title": "Мёртвые души", "author": "Николай Гоголь",
     "ann": "<p>Поэма о похождениях Чичикова.</p>",
     "formats": [("fb2", "application/fb2+zip"),
                 ("epub", "application/epub+zip")]},
    {"id": 4, "title": "Евгений Онегин", "author": "Александр Пушкин",
     "ann": "<p>Роман в стихах.</p>",
     "formats": [("epub", "application/epub+zip"),
                 ("pdf", "application/pdf")]},
    {"id": 5, "title": "Тихий Дон", "author": "Михаил Шолохов",
     "ann": "<p>Роман о донском казачестве.</p>",
     "formats": [("epub", "application/epub+zip"),
                 ("pdf", "application/pdf")]},
    {"id": 6, "title": "Анна Каренина", "author": "Лев Толстой",
     "ann": "<p>Семейная история на фоне эпохи.</p>",
     "formats": [("epub", "application/epub+zip"),
                 ("fb2", "application/fb2+zip")]},
    {"id": 7, "title": "Отцы и дети", "author": "Иван Тургенев",
     "ann": "<p>Конфликт двух поколений.</p>",
     "formats": [("epub", "application/epub+zip")]},
    {"id": 8, "title": "Обломов", "author": "Иван Гончаров",
     "ann": "<p>История Ильи Обломова.</p>",
     "formats": [("fb2", "application/fb2+zip")]},
]

BOOKS_BY_ID = {b["id"]: b for b in BOOKS}

FILE_MIME = {
    "epub": "application/epub+zip",
    "fb2": "application/fb2+zip",
    "pdf": "application/pdf",
}

ATOM_NAV = "application/atom+xml;profile=opds-catalog;kind=navigation"
ATOM_ACQ = "application/atom+xml;profile=opds-catalog;kind=acquisition"
OPDS_JSON = "application/opds+json; charset=utf-8"


def png_bytes():
    """Минимальный валидный PNG 8x8 (серый)."""
    def chunk(typ, data):
        return (struct.pack(">I", len(data)) + typ + data
                + struct.pack(">I", zlib.crc32(typ + data) & 0xFFFFFFFF))

    ihdr = struct.pack(">IIBBBBB", 8, 8, 8, 2, 0, 0, 0)
    raw = b"".join(b"\x00" + b"\x40\x40\x40" * 8 for _ in range(8))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr)
            + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


PNG = png_bytes()


def esc(text):
    return sx.escape(text)


# ---------------------------------------------------------------- Atom

def atom_link(rel, href, link_type, title=None):
    attrs = 'rel="%s" type="%s" href="%s"' % (esc(rel), esc(link_type),
                                              esc(href))
    if title:
        attrs += ' title="%s"' % esc(title)
    return "  <link %s/>" % attrs


def atom_entry_nav(name, href, kind=ATOM_NAV):
    return ("""  <entry>
    <id>urn:ruslibrary-test:%s</id>
    <title>%s</title>
    <updated>%s</updated>
%s
  </entry>""" % (esc(urllib.parse.quote(name)), esc(name), TS,
                 atom_link("subsection", href, kind)))


def atom_entry_acq(book, links):
    return ("""  <entry>
    <id>urn:ruslibrary-test:book:%d</id>
    <title>%s</title>
    <author><name>%s</name></author>
    <updated>%s</updated>
    <content type="html">%s</content>
%s
  </entry>""" % (book["id"], esc(book["title"]), esc(book["author"]), TS,
                 esc(book["ann"]), "\n".join("  " + l.strip() for l in links)))


def atom_feed(title, feed_id, links, entries, kind=ATOM_NAV):
    return ("""<?xml version="1.0" encoding="utf-8"?>
<feed xmlns="http://www.w3.org/2005/Atom"
      xmlns:opds="http://opds-spec.org/2010/catalog">
  <id>%s</id>
  <title>%s</title>
  <updated>%s</updated>
  <author><name>Rus.Library test server</name></author>
%s

%s
</feed>""" % (feed_id, esc(title), TS, "\n".join(links), "\n\n".join(entries))
            ).encode("utf-8")


def book_acq_links(base, book):
    return [atom_link("http://opds-spec.org/acquisition", "%s/books/%d.%s"
                      % (base, book["id"], ext), mime)
            for ext, mime in book["formats"]]


def book_cover_links(base, book_id, thumb=True, cover=True):
    links = []
    if cover:
        links.append(atom_link("http://opds-spec.org/image",
                               "%s/covers/%d.png" % (base, book_id),
                               "image/png"))
    if thumb:
        links.append(atom_link("http://opds-spec.org/image/thumbnail",
                               "%s/covers/%d_thumb.png" % (base, book_id),
                               "image/png"))
    return links


def opds1_new_entries(base):
    """new.xml: entry 1 — обычная (все форматы + facet-линк); entry 3 —
    borrow + indirectAcquisition; entry 4 — pdf без rel и thumbnail
    без cover."""
    b1 = BOOKS_BY_ID[1]
    entry1_links = book_cover_links(base, 1) + book_acq_links(base, b1) + [
        atom_link("http://opds-spec.org/facet",
                  "%s/opds1/popular.xml" % base, ATOM_NAV)]
    entry1 = atom_entry_acq(b1, entry1_links)

    b3 = BOOKS_BY_ID[3]
    entry3_links = book_cover_links(base, 3, thumb=False) + [
        # borrow-линк с настоящим форматом в дочернем indirectAcquisition
        '  <link rel="http://opds-spec.org/acquisition/borrow" '
        'type="%s" href="%s/books/3.epub">\n'
        '    <opds:indirectAcquisition type="application/epub+zip"/>\n'
        '  </link>' % (ATOM_ACQ, base)]
    entry3 = atom_entry_acq(b3, entry3_links)

    b4 = BOOKS_BY_ID[4]
    entry4_links = book_cover_links(base, 4, cover=False) + [
        atom_link("http://opds-spec.org/acquisition",
                  "%s/books/4.epub" % base, "application/epub+zip"),
        # pdf без acquisition-rel: клиент обязан распознать (parser.c)
        atom_link("", "%s/books/4.pdf" % base, "application/pdf")]
    entry4 = atom_entry_acq(b4, entry4_links)

    b2 = BOOKS_BY_ID[2]
    entry2 = atom_entry_acq(b2, book_cover_links(base, 2)
                            + book_acq_links(base, b2))
    return [entry1, entry2, entry3, entry4]


# ---------------------------------------------------------------- OPDS 2

def pub_json(base, book, links, images=None):
    doc = {
        "metadata": {
            "@type": "http://schema.org/Book",
            "title": book["title"],
            "author": {"name": book["author"]},
            "identifier": "urn:ruslibrary-test:book:%d" % book["id"],
            "language": "ru",
            "modified": TS,
            "description": book["ann"],
        },
        "links": links,
    }
    if images:
        doc["images"] = images
    return doc


def pub_images_cover(base, book_id):
    return [
        {"href": "%s/covers/%d.png" % (base, book_id), "type": "image/png",
         "width": 800, "height": 1200},
        {"href": "%s/covers/%d_thumb.png" % (base, book_id),
         "type": "image/png", "width": 160, "height": 240},
    ]


def pub_cover_links(base, book_id):
    """Обложки как Link Objects (для JSON-публикаций)."""
    return [
        {"rel": "http://opds-spec.org/image",
         "href": "%s/covers/%d.png" % (base, book_id),
         "type": "image/png"},
        {"rel": "http://opds-spec.org/image/thumbnail",
         "href": "%s/covers/%d_thumb.png" % (base, book_id),
         "type": "image/png"},
    ]


def pub_acq(rel, href, mime, extra=None):
    link = {"rel": rel, "href": href, "type": mime}
    if extra:
        link.update(extra)
    return link


def opds2_pub(base, book, cover_mode="images"):
    """Публикация книги: cover_mode — images (RWPM), links (rel-ссылки),
    borrow (borrow + indirectAcquisition + манифест-линк), none."""
    acq = [pub_acq("http://opds-spec.org/acquisition/open-access",
                   "%s/books/%d.%s" % (base, book["id"], ext), mime)
           for ext, mime in book["formats"]]
    if cover_mode == "images":
        return pub_json(base, book, acq, pub_images_cover(base, book["id"]))
    if cover_mode == "links":
        links = pub_cover_links(base, book["id"]) + acq
        return pub_json(base, book, links)
    if cover_mode == "borrow":
        return pub_json(base, book, [
            pub_acq("http://opds-spec.org/acquisition/borrow",
                    "%s/books/%d.epub" % (base, book["id"]), "text/html",
                    {"properties": {"indirectAcquisition":
                                    [{"type": "application/epub+zip"}]}}),
            # манифест издания — описание, а не файл: в скачивание не должен
            pub_acq("http://opds-spec.org/acquisition/open-access",
                    "%s/pubs/%d.json" % (base, book["id"]),
                    "application/opds-publication+json"),
        ])
    return pub_json(base, book, acq)


# ---------------------------------------------------------------- Handler

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "opds-test/1.0"

    def log_message(self, *args):
        pass

    def reply(self, body, ctype=None, status=200, headers=None):
        self.send_response(status)
        if ctype:
            self.send_header("Content-Type", ctype)
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def reply_text(self, text, ctype=None, status=200, headers=None):
        self.reply(text.encode("utf-8"), ctype, status, headers)

    @property
    def base(self):
        host = self.headers.get("Host") or "127.0.0.1"
        return "http://" + host

    def route(self):
        path = urllib.parse.urlparse(self.path)
        qs = urllib.parse.parse_qs(path.query, keep_blank_values=True)
        return path.path, qs

    def do_GET(self):
        path, qs = self.route()
        try:
            handler = ROUTES.get(path)
            if handler:
                handler(self, qs)
            elif BOOK_FILE_RE.match(path):
                self.serve_book(path)
            elif re.match(r"^/covers/\d+(_thumb)?\.png$", path):
                self.reply(PNG, "image/png")
            else:
                self.reply_text("not found\n", "text/plain", 404)
        except Exception as exc:  # pragma: no cover — падение в лог
            import traceback
            traceback.print_exc()
            self.reply_text("server error: %s\n" % exc, "text/plain", 500)

    # ---------------------------------------------------------- static

    def serve_book(self, path):
        match = BOOK_FILE_RE.match(path)
        book_id, ext = int(match.group(1)), match.group(2)
        book = BOOKS_BY_ID.get(book_id)
        if not book or ext not in dict(book["formats"]):
            self.reply_text("no such book\n", "text/plain", 404)
            return
        body = ("FAKEBOOK id=%d ext=%s\n" % (book_id, ext)).encode("utf-8")
        body += b"x" * 2048
        self.reply(body, FILE_MIME[ext])

    # ---------------------------------------------------------- OPDS 1

    def opds1_root(self, qs, descriptor_only=False):
        base = self.base
        links = [
            atom_link("self", "%s/opds1/root.xml" % base, ATOM_NAV),
            atom_link("start", "%s/opds1/root.xml" % base, ATOM_NAV),
        ]
        if descriptor_only:
            links.append(atom_link(
                "search", "%s/opensearch.xml" % base,
                "application/opensearchdescription+xml"))
        else:
            links += [
                atom_link("search", "%s/opensearch.xml" % base,
                          "application/opensearchdescription+xml"),
                atom_link("search",
                          "%s/opds1/search.atom?q={searchTerms}" % base,
                          ATOM_ACQ),
            ]
        entries = [atom_entry_nav("Новинки", "%s/opds1/new.xml" % base)]
        if not descriptor_only:
            entries.append(atom_entry_nav("Все книги",
                                          "%s/opds1/all.xml" % base))
        self.reply(atom_feed("Тестовый каталог OPDS 1 (Atom)",
                             "urn:ruslibrary-test:opds1-root", links, entries))

    def opds1_new(self, qs):
        base = self.base
        links = [atom_link("self", "%s/opds1/new.xml" % base, ATOM_ACQ),
                 atom_link("up", "%s/opds1/root.xml" % base, ATOM_NAV,
                           "Тестовый каталог OPDS 1 (Atom)")]
        self.reply(atom_feed("Новинки", "urn:ruslibrary-test:opds1-new",
                             links, opds1_new_entries(base), ATOM_ACQ))

    def opds1_all(self, qs, page=1):
        base = self.base
        self_href = "%s/opds1/all%s.xml" % (base, "" if page == 1 else "-2")
        other = "%s/opds1/all%s.xml" % (base, "-2" if page == 1 else "")
        links = [atom_link("self", self_href, ATOM_ACQ),
                 atom_link("up", "%s/opds1/root.xml" % base, ATOM_NAV,
                           "Тестовый каталог OPDS 1 (Atom)")]
        if page == 1:
            links.append(atom_link("next", other, ATOM_ACQ))
        else:
            links.append(atom_link("previous", other, ATOM_ACQ))
        links.append(atom_link("first",
                               "%s/opds1/all.xml" % base, ATOM_ACQ))
        links.append(atom_link("last", other, ATOM_ACQ))
        ids = (5, 6) if page == 1 else (7, 8)
        entries = [atom_entry_acq(BOOKS_BY_ID[i],
                                  book_cover_links(base, i)
                                  + book_acq_links(base, BOOKS_BY_ID[i]))
                   for i in ids]
        self.reply(atom_feed("Все книги — страница %d" % page,
                             "urn:ruslibrary-test:opds1-all-%d" % page,
                             links, entries, ATOM_ACQ))

    def opds1_search(self, qs):
        base = self.base
        query = (qs.get("q") or [""])[0]
        found = search_books(query)
        links = [atom_link("self", self.path, ATOM_ACQ)]
        entries = [atom_entry_acq(b, book_cover_links(base, b["id"])
                                  + book_acq_links(base, b))
                   for b in found]
        self.reply(atom_feed("Поиск: %s" % query,
                             "urn:ruslibrary-test:opds1-search", links,
                             entries, ATOM_ACQ))

    def opensearch(self, qs):
        base = self.base
        self.reply((
            '<?xml version="1.0" encoding="utf-8"?>\n'
            '<OpenSearchDescription xmlns="http://a9.com/-/spec/opensearch/1.1/">'
            "<ShortName>RusLibrary test</ShortName>"
            "<Url type=\"%s\" "
            'template="%s/opds1/search.atom?q={searchTerms}"/>'
            "</OpenSearchDescription>" % (ATOM_ACQ, base)).encode("utf-8"),
            "application/opensearchdescription+xml")

    # ---------------------------------------------------------- OPDS 2

    def opds2_root(self, qs):
        base = self.base
        doc = {
            "metadata": {"title": "Тестовый каталог OPDS 2 (JSON)",
                         "identifier": "urn:ruslibrary-test:opds2-root"},
            "links": [
                {"rel": "self", "href": "%s/opds2/root.json" % base,
                 "type": "application/opds+json"},
                {"rel": "search",
                 "href": "%s/opds2/search.json?q={searchTerms}" % base,
                 "type": "application/opds+json"},
            ],
            "navigation": [
                {"href": "%s/opds2/new.json" % base, "title": "Новинки",
                 "type": "application/opds+json"},
                {"href": "%s/opds2/books.json" % base, "title": "Все книги",
                 "type": "application/opds+json"},
            ],
            "groups": [
                {"metadata": {"title": "По авторам", "numberOfItems": 2},
                 "navigation": [
                     {"href": "%s/opds2/byauthor.json" % base,
                      "title": "Лев Толстой",
                      "type": "application/opds+json"}]},
                {"metadata": {"title": "Популярное"},
                 "links": [{"rel": "self",
                            "href": "%s/opds2/popular.json" % base,
                            "type": "application/opds+json"}],
                 "publications": [
                     opds2_pub(base, BOOKS_BY_ID[1], "images"),
                     opds2_pub(base, BOOKS_BY_ID[2], "links")]},
            ],
        }
        self.reply(json_bytes(doc), OPDS_JSON)

    def opds2_new(self, qs):
        base = self.base
        doc = {
            "metadata": {"title": "Новинки"},
            "links": [{"rel": "self", "href": self.base + self.path,
                       "type": "application/opds+json"}],
            "publications": [
                opds2_pub(base, BOOKS_BY_ID[1], "images"),
                opds2_pub(base, BOOKS_BY_ID[2], "links"),
                opds2_pub(base, BOOKS_BY_ID[3], "borrow"),
                opds2_pub(base, BOOKS_BY_ID[4], "none"),
            ],
        }
        self.reply(json_bytes(doc), OPDS_JSON)

    def opds2_books(self, qs, page=1):
        base = self.base
        self_href = "%s/opds2/books%s.json" % (base, "" if page == 1 else "-2")
        other = "%s/opds2/books%s.json" % (base, "-2" if page == 1 else "")
        links = [{"rel": "self", "href": self_href,
                  "type": "application/opds+json"}]
        if page == 1:
            links.append({"rel": "next", "href": other,
                          "type": "application/opds+json"})
        else:
            links.append({"rel": "previous", "href": other,
                          "type": "application/opds+json"})
        links += [
            {"rel": "first", "href": base + "/opds2/books.json",
             "type": "application/opds+json"},
            {"rel": "last", "href": other, "type": "application/opds+json"},
        ]
        ids = (5, 6) if page == 1 else (7, 8)
        doc = {
            "metadata": {"title": "Все книги — страница %d" % page},
            "links": links,
            "publications": [opds2_pub(base, BOOKS_BY_ID[i], "images")
                             for i in ids],
        }
        self.reply(json_bytes(doc), OPDS_JSON)

    def opds2_byauthor(self, qs):
        base = self.base
        doc = {
            "metadata": {"title": "Лев Толстой"},
            "links": [{"rel": "self", "href": self.base + self.path,
                       "type": "application/opds+json"}],
            "publications": [opds2_pub(base, BOOKS_BY_ID[1], "images"),
                             opds2_pub(base, BOOKS_BY_ID[6], "images")],
        }
        self.reply(json_bytes(doc), OPDS_JSON)

    def opds2_search(self, qs):
        base = self.base
        query = (qs.get("q") or [""])[0]
        doc = {
            "metadata": {"title": "Поиск: %s" % query},
            "links": [{"rel": "self", "href": self.base + self.path,
                       "type": "application/opds+json"}],
            "publications": [opds2_pub(base, b, "images")
                             for b in search_books(query)],
        }
        self.reply(json_bytes(doc), OPDS_JSON)

    def opds2_pub_manifest(self, qs):
        base = self.base
        book = BOOKS_BY_ID[3]
        doc = pub_json(base, book, [
            pub_acq("http://opds-spec.org/acquisition/open-access",
                    "%s/books/3.epub" % base, "application/epub+zip")])
        self.reply(json_bytes(doc), "application/opds-publication+json")

    # ---------------------------------------------------------- edge

    def edge1_root(self, qs):
        # Atom без Content-Type: клиент обязан опознать по первому байту
        base = self.base
        entries = [atom_entry_nav("Раздел", "%s/edge1/sub.xml" % base)]
        self.reply(atom_feed("Edge: Atom без Content-Type",
                             "urn:ruslibrary-test:edge1",
                             [atom_link("self", self.base + self.path,
                                        ATOM_NAV)], entries))

    def edge1_sub(self, qs):
        base = self.base
        b1 = BOOKS_BY_ID[1]
        # относительная ссылка ../books/1.epub против /edge1/sub.xml
        links = [atom_link("http://opds-spec.org/acquisition",
                           "../books/1.epub", "application/epub+zip")]
        self.reply(atom_feed("Edge: acquisition без Content-Type",
                             "urn:ruslibrary-test:edge1-sub", [], [
                                 atom_entry_acq(b1, links)], ATOM_ACQ),
             None)  # Content-Type не отдаём вовсе

    def edge2_root(self, qs):
        base = self.base
        doc = {
            "metadata": {"title": "Edge: JSON без Content-Type"},
            "navigation": [{"href": "%s/opds2/new.json" % base,
                            "title": "Новинки"}],
        }
        # Content-Type — октет-стрим: решает первый байт тела
        self.reply(json_bytes(doc), "application/octet-stream")

    def edge3_root(self, qs):
        base = self.base
        doc = {
            "metadata": {"title": "Edge: BOM"},
            "navigation": [{"href": "%s/opds2/new.json" % base,
                            "title": "Новинки"}],
        }
        body = b"\xEF\xBB\xBF" + json_bytes(doc)
        self.reply(body, OPDS_JSON)

    def edge4_redirect(self, qs):
        self.reply_text("moved\n", "text/plain", 302,
                        {"Location": "/opds1/root.xml"})

    def edge5_auth(self, qs):
        self.reply_text("auth required\n", "text/plain", 401,
                        {"WWW-Authenticate": 'Basic realm="opds-test"'})

    def edge6_boom(self, qs):
        self.reply_text("boom\n", "text/plain", 500)

    def edge7_empty(self, qs):
        self.reply(b"", ATOM_NAV)

    def edge9_broken(self, qs):
        self.reply("<feed><title>сломанный</title></feed NO".encode("utf-8"),
                   ATOM_NAV)


BOOK_FILE_RE = re.compile(r"^/books/(\d+)\.(epub|fb2|pdf)$")


def search_books(query):
    query = (query or "").strip().lower()
    if not query:
        return []
    return [b for b in BOOKS
            if query in b["title"].lower() or query in b["author"].lower()]


def json_bytes(doc):
    return json.dumps(doc, ensure_ascii=False, indent=1).encode("utf-8")


ROUTES = {
    "/health": lambda self, qs: self.reply_text("opds-test-server\n",
                                                "text/plain"),
    "/opensearch.xml": Handler.opensearch,
    "/opds1/root.xml": Handler.opds1_root,
    "/opds1/root2.xml": lambda self, qs: Handler.opds1_root(self, qs,
                                                            descriptor_only=True),
    "/opds1/new.xml": Handler.opds1_new,
    "/opds1/all.xml": lambda self, qs: Handler.opds1_all(self, qs, page=1),
    "/opds1/all-2.xml": lambda self, qs: Handler.opds1_all(self, qs, page=2),
    "/opds1/search.atom": Handler.opds1_search,
    "/opds2/root.json": Handler.opds2_root,
    "/opds2/new.json": Handler.opds2_new,
    "/opds2/books.json": lambda self, qs: Handler.opds2_books(self, qs, page=1),
    "/opds2/books-2.json": lambda self, qs: Handler.opds2_books(self, qs,
                                                                page=2),
    "/opds2/byauthor.json": Handler.opds2_byauthor,
    "/opds2/popular.json": Handler.opds2_byauthor,  # содержимое не важно
    "/opds2/search.json": Handler.opds2_search,
    "/opds2/pub3.json": Handler.opds2_pub_manifest,
    "/edge1/root.xml": Handler.edge1_root,
    "/edge1/sub.xml": Handler.edge1_sub,
    "/edge2/root.json": Handler.edge2_root,
    "/edge3/root.json": Handler.edge3_root,
    "/edge4/root.xml": Handler.edge4_redirect,
    "/edge5/root.xml": Handler.edge5_auth,
    "/edge6/root.xml": Handler.edge6_boom,
    "/edge7/root.xml": Handler.edge7_empty,
    "/edge9/root.xml": Handler.edge9_broken,
}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=8899)
    args = parser.parse_args()
    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    server.daemon_threads = True
    print("opds-test-server on http://127.0.0.1:%d" % args.port, flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
