#!/usr/bin/env python3
"""Rifinisce il sito statico generato da DocC per i motori di ricerca.

Uso:
  python3 rifinisci_docc.py <cartella_sito> <url_base> <file_catalogo.md>

Esempio:
  python3 rifinisci_docc.py site https://giuseppe-macario.github.io/CodecLab CodecLab/CodecLab.docc/CodecLab.md

Le pagine di DocC sono costruite dal browser con JavaScript: senza JavaScript ogni pagina
è lo stesso guscio vuoto, con il titolo generico "Documentation". Lo script:

1. scrive <cartella_sito>/index.html, che porta subito alla documentazione;
2. nella pagina principale della documentazione (documentation/<modulo>/index.html)
   imposta la lingua italiana, il titolo, la descrizione, il canonical e i dati strutturati,
   e mette nel blocco <noscript> il testo della pagina del catalogo (CodecLab.md) in HTML.
   Chi ha JavaScript vede DocC come sempre; i motori che non lo eseguono leggono il testo.

La presentazione si scrive in un solo posto, il file del catalogo DocC.
Se la struttura del guscio cambia in una versione futura di DocC, lo script lo segnala
e lascia il file com'è, senza fermare la pubblicazione.
"""
import html
import json
import os
import re
import sys

TITLE = "CodecLab – Laboratorio per Mac di codifica H.264 e HEVC e analisi della qualità"
OWNER_SITE = "https://giuseppe-macario.github.io"
REPO = "https://github.com/giuseppe-macario/CodecLab"


# ---------------------------------------------------------------- Markdown del catalogo -> HTML

def inline(text):
    """Grassetto, codice e riferimenti ai simboli (``Tipo``) di una riga di testo."""
    parts = re.split(r"(``[^`]+``|`[^`]+`)", text)
    out = []
    for part in parts:
        if part.startswith("``") and part.endswith("``"):
            name = part[2:-2]
            # i tipi di primo livello hanno la pagina in documentation/<modulo>/<tipo>/
            out.append(f'<a href="{html.escape(name.lower())}/"><code>{html.escape(name)}</code></a>')
        elif part.startswith("`") and part.endswith("`"):
            out.append(f"<code>{html.escape(part[1:-1])}</code>")
        else:
            esc = html.escape(part, quote=False)
            out.append(re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", esc))
    return "".join(out)


def markdown_to_html(md):
    """Converte il sottoinsieme di Markdown usato nelle pagine del catalogo DocC."""
    lines = md.splitlines()
    out, para, list_tag = [], [], None
    title, abstract = None, None

    def flush_para():
        nonlocal para, abstract
        if para:
            text = " ".join(s.strip() for s in para)
            if abstract is None:
                abstract = text
            out.append(f"<p>{inline(text)}</p>")
            para = []

    def close_list():
        nonlocal list_tag
        if list_tag:
            out.append(f"</{list_tag}>")
            list_tag = None

    for line in lines:
        stripped = line.strip()
        heading = re.match(r"^(#{1,4})\s+(.*)$", stripped)
        item_ul = re.match(r"^[-*]\s+(.*)$", stripped)
        item_ol = re.match(r"^\d+\.\s+(.*)$", stripped)
        if heading:
            flush_para(); close_list()
            level, text = len(heading.group(1)), heading.group(2)
            text = text.replace("``", "") if level == 1 else text
            if level == 1:
                title = text
            out.append(f"<h{level}>{inline(text)}</h{level}>")
        elif item_ul or item_ol:
            flush_para()
            tag = "ul" if item_ul else "ol"
            if list_tag != tag:
                close_list()
                out.append(f"<{tag}>")
                list_tag = tag
            out.append(f"<li>{inline((item_ul or item_ol).group(1))}</li>")
        elif not stripped:
            flush_para(); close_list()
        else:
            close_list()
            para.append(stripped)
    flush_para(); close_list()
    return title, abstract, "\n".join(out)


# ---------------------------------------------------------------- Pagine del sito

def redirect_page(docs_path, docs_url):
    return f"""<!DOCTYPE html>
<html lang="it">
<head>
<meta charset="utf-8">
<title>CodecLab</title>
<link rel="canonical" href="{docs_url}">
<meta http-equiv="refresh" content="0; url={docs_path}">
</head>
<body>
<p><a href="{docs_path}">Documentazione di CodecLab</a></p>
</body>
</html>
"""


def head_tags(description, docs_url):
    data = {
        "@context": "https://schema.org",
        "@type": "SoftwareApplication",
        "name": "CodecLab",
        "description": description,
        "url": docs_url,
        "inLanguage": "it",
        "applicationCategory": "MultimediaApplication",
        "operatingSystem": "macOS 26 or later",
        "softwareRequirements": "FFmpeg",
        "downloadUrl": REPO + "/releases/latest",
        "offers": {"@type": "Offer", "price": 0},
        "author": {"@type": "Person", "@id": f"{OWNER_SITE}/#person",
                   "name": "Giuseppe Macario", "url": OWNER_SITE + "/"},
        "sameAs": [REPO],
    }
    d = html.escape(description)
    t = html.escape(TITLE)
    return (f'<meta name="description" content="{d}">'
            f'<meta name="author" content="Giuseppe Macario">'
            f'<link rel="canonical" href="{docs_url}">'
            f'<meta property="og:type" content="website">'
            f'<meta property="og:title" content="{t}">'
            f'<meta property="og:description" content="{d}">'
            f'<meta property="og:url" content="{docs_url}">'
            f'<meta property="og:locale" content="it_IT">'
            f'<meta name="twitter:card" content="summary">'
            f'<meta name="twitter:site" content="@gius_macario">'
            f'<script type="application/ld+json">{json.dumps(data, ensure_ascii=False)}</script>')


def patch_shell(page, description, docs_url, body_html):
    """Restituisce (pagina modificata, avvisi). Ogni modifica è indipendente dalle altre."""
    warnings = []

    page, n = re.subn(r"<html\b[^>]*>", '<html lang="it">', page, count=1)
    if not n:
        warnings.append("tag <html> non trovato: lingua non impostata")

    page, n = re.subn(r"<title>.*?</title>",
                      f"<title>{html.escape(TITLE)}</title>" + head_tags(description, docs_url),
                      page, count=1, flags=re.S)
    if not n:
        warnings.append("<title> non trovato: titolo, descrizione e dati strutturati non aggiunti")

    fallback = f"<noscript><div>{body_html}</div></noscript>"
    page, n = re.subn(r"<noscript>.*?</noscript>", lambda m: fallback, page, count=1, flags=re.S)
    if not n:
        page, n = re.subn(r"(<body\b[^>]*>)", lambda m: m.group(1) + fallback, page, count=1)
        if not n:
            warnings.append("<body> non trovato: testo per i motori di ricerca non aggiunto")
    return page, warnings


def main():
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    site, base, catalog = sys.argv[1], sys.argv[2].rstrip("/"), sys.argv[3]

    with open(catalog, encoding="utf-8") as f:
        title, abstract, body_html = markdown_to_html(f.read())
    module = (title or "").strip().lower()
    if not module or not abstract:
        sys.exit(f"{catalog}: servono un titolo (# ``Modulo``) e un primo paragrafo (il riassunto).")

    docs_path = f"documentation/{module}/"
    docs_url = f"{base}/{docs_path}"

    with open(os.path.join(site, "index.html"), "w", encoding="utf-8") as f:
        f.write(redirect_page(docs_path, docs_url))
    print(f"index.html: reindirizzamento a {docs_path}")

    shell = os.path.join(site, docs_path, "index.html")
    if not os.path.isfile(shell):
        print(f"::warning::{shell} non trovato: pagina principale della documentazione non rifinita")
        return
    with open(shell, encoding="utf-8") as f:
        page = f.read()
    page, warnings = patch_shell(page, abstract, docs_url, body_html)
    with open(shell, "w", encoding="utf-8") as f:
        f.write(page)
    for w in warnings:
        print(f"::warning::{shell}: {w}")
    print(f"{docs_path}index.html: rifinita" + (f" con {len(warnings)} avvisi" if warnings else ""))


if __name__ == "__main__":
    main()
