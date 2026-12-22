#!/usr/bin/env python3
"""Genera sitemap.xml per una documentazione DocC pubblicata su GitHub Pages.

Uso:
  python3 make_sitemap.py <cartella_sito> <url_base>

Esempio:
  python3 make_sitemap.py site https://giuseppe-macario.github.io/CodecLab

Legge <cartella_sito>/index/index.json e include la pagina principale della
documentazione e le pagine di primo livello (tipi, protocolli, articoli).
Esclude metodi, proprietà, inizializzatori e implementazioni ereditate, e ogni pagina
che contiene <meta name="robots" content="noindex…"> (rifinisci_docc.py la mette nelle pagine
generate da DocC): una pagina esclusa dai risultati di ricerca non va nella sitemap.
Va quindi eseguito dopo rifinisci_docc.py.
Il file viene scritto in <cartella_sito>/sitemap.xml.
"""
import json
import os
import re
import sys

NOINDEX = re.compile(r'<meta\s+name="robots"\s+content="[^"]*noindex', re.I)
from xml.sax.saxutils import escape


def docc_paths(site):
    with open(os.path.join(site, "index", "index.json"), encoding="utf-8") as f:
        index = json.load(f)
    paths = set()

    def walk(nodes):
        for node in nodes:
            path = node.get("path")
            if path:
                parts = [p for p in path.split("/") if p]
                # /documentation/<modulo>            -> pagina principale della documentazione
                # /documentation/<modulo>/<pagina>   -> tipi e articoli di primo livello
                if parts[:1] in (["documentation"], ["tutorials"]) and len(parts) <= 3:
                    paths.add("/" + "/".join(parts) + "/")
            walk(node.get("children", []))

    for nodes in index.get("interfaceLanguages", {}).values():
        walk(nodes)
    return sorted(paths, key=lambda p: (p.count("/"), p))


def is_noindex(site, path):
    """Vero se la pagina del percorso ha il meta robots con noindex."""
    try:
        with open(os.path.join(site, path.strip("/"), "index.html"), encoding="utf-8") as f:
            return bool(NOINDEX.search(f.read()))
    except OSError:
        return False


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    site, base = sys.argv[1], sys.argv[2].rstrip("/")
    paths = docc_paths(site)
    if not paths:
        sys.exit("Nessuna pagina trovata in index/index.json: controlla la build di DocC.")
    excluded = [p for p in paths if is_noindex(site, p)]
    paths = [p for p in paths if p not in excluded]
    urls = "\n".join(f"  <url><loc>{escape(base + p)}</loc></url>" for p in paths)
    xml = ('<?xml version="1.0" encoding="UTF-8"?>\n'
           '<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n'
           f"{urls}\n</urlset>\n")
    with open(os.path.join(site, "sitemap.xml"), "w", encoding="utf-8") as f:
        f.write(xml)
    print(f"sitemap.xml: {len(paths)} URL" + (f", {len(excluded)} esclusi (noindex)" if excluded else ""))


if __name__ == "__main__":
    main()
