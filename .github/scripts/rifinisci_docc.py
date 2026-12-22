#!/usr/bin/env python3
"""Rifinisce il sito statico generato da DocC per i motori di ricerca.

Uso:
  python3 rifinisci_docc.py <cartella_sito> <url_base> <file_catalogo.md> [file_licenza]

Esempio:
  python3 rifinisci_docc.py site https://giuseppe-macario.github.io/CodecLab CodecLab/CodecLab.docc/CodecLab.md

Le pagine di DocC sono costruite dal browser con JavaScript: senza JavaScript ogni pagina
è lo stesso guscio vuoto, con il titolo generico "Documentation" e il messaggio
"This page requires JavaScript". Lo script:

1. scrive <cartella_sito>/index.html, che porta subito alla documentazione;
2. nella pagina principale della documentazione (documentation/<modulo>/index.html)
   imposta lingua, titolo, descrizione, canonical, autore, copyright e dati strutturati,
   e mette nel blocco <noscript> il testo della pagina del catalogo (CodecLab.md) in HTML;
3. fa lo stesso in tutte le altre pagine (tipi, metodi, proprietà, articoli), prendendo
   titolo, riassunto, dichiarazione, testo e argomenti dal file JSON che DocC ha generato
   per ogni pagina (data/documentation/<modulo>/<pagina>.json).

Chi ha JavaScript vede DocC come sempre; i motori che non lo eseguono leggono il testo.
Il copyright (anno e titolare) si legge dal file della licenza (predefinito: LICENSE).

In ogni pagina lo script inserisce anche il piè di pagina di footer.html (nella cartella del
catalogo, accanto a <file_catalogo.md>), con il segnaposto {{ANNO}} sostituito dall'anno della
licenza. I blocchi <style> vanno in <head> (HTML non li ammette in <body>), il resto prima di
</body>, fuori da <div id="app">, dove JavaScript di DocC costruisce la pagina: resta così
com'è, sotto il piè di pagina di DocC, con JavaScript e senza.

Le pagine che DocC genera da sé, senza testo dell'autore, ricevono <meta name="robots"
content="noindex, follow"> e solo titolo, lingua, autore, copyright e piè di pagina:
i membri ereditati da altri moduli o sintetizzati dal compilatore (per esempio i modificatori
di View di SwiftUI, o != di Equatable), riconoscibili da «::SYNTHESIZED::» nell'identificativo,
e le pagine che li elencano («Equatable Implementations», «View Implementations»…).
make_sitemap.py le esclude dalla sitemap.

Se la struttura del guscio o dei file JSON cambia in una versione futura di DocC, lo script
lo segnala e lascia le pagine com'erano, senza fermare la pubblicazione.

Lo stesso vale per le correzioni a DocC (SHIM, e la regola #app:empty di footer.html): lo script
controlla nei file JavaScript di DocC che ci sia ancora ciò su cui si basano, e se manca lo segnala
con un avviso nel riepilogo del workflow (vedi DOCC_CHECKS).
"""
import html
import json
import os
import re
import sys
from urllib.parse import quote

TITLE = "CodecLab – Laboratorio per Mac di codifica H.264 e HEVC e analisi della qualità"
PRODUCT = "CodecLab"
AUTHOR = "Giuseppe Macario"
OWNER_SITE = "https://giuseppe-macario.github.io"
REPO = "https://github.com/giuseppe-macario/CodecLab"
LICENSE_URL = REPO + "/blob/main/LICENSE"
MAX_DESCRIPTION = 300

# Le intestazioni di DocC sono in inglese: nel testo per i motori di ricerca si scrivono in italiano.
# Quelle che non sono qui restano come sono.
ROLES = {
    "Structure": "Struttura", "Class": "Classe", "Enumeration": "Enumerazione",
    "Protocol": "Protocollo", "Extension": "Estensione", "Type Alias": "Alias di tipo",
    "Associated Type": "Tipo associato", "Instance Method": "Metodo",
    "Instance Property": "Proprietà", "Instance Subscript": "Subscript",
    "Type Method": "Metodo di tipo", "Type Property": "Proprietà di tipo",
    "Type Subscript": "Subscript di tipo", "Initializer": "Inizializzatore",
    "Case": "Caso", "Function": "Funzione", "Operator": "Operatore",
    "Global Variable": "Variabile globale", "Macro": "Macro", "Article": "Articolo",
    "Framework": "Modulo", "Module": "Modulo",
}
SECTIONS = {
    "Overview": "Panoramica", "Discussion": "Approfondimento", "Topics": "Argomenti",
    "Initializers": "Inizializzatori", "Instance Properties": "Proprietà",
    "Instance Methods": "Metodi", "Type Properties": "Proprietà di tipo",
    "Type Methods": "Metodi di tipo", "Enumeration Cases": "Casi",
    "Structures": "Strutture", "Classes": "Classi", "Enumerations": "Enumerazioni",
    "Protocols": "Protocolli", "Type Aliases": "Alias di tipo", "Operators": "Operatori",
    "Subscripts": "Subscript", "Functions": "Funzioni", "Associated Types": "Tipi associati",
    "Default Implementations": "Implementazioni predefinite", "See Also": "Vedi anche",
    "Relationships": "Relazioni", "Conforms To": "Conforme a", "Parameters": "Parametri",
    "Return Value": "Valore restituito",
    "Note": "Nota", "Important": "Importante", "Warning": "Attenzione", "Tip": "Suggerimento",
}
PERSON_ID = f"{OWNER_SITE}/#person"
YEAR_PLACEHOLDER = "{{ANNO}}"
NOINDEX = '<meta name="robots" content="noindex, follow">'

# Correzioni a due comportamenti di DocC che Lighthouse (PageSpeed Insights) segnala in Best Practices.
# Lo script va in <head> subito dopo <meta charset>: gli script di DocC sono «defer» e partono
# solo a pagina letta, quindi dopo questo.
# 1. DocC salva la posizione di scorrimento con window.addEventListener('unload', …). Chrome non
#    permette più «unload» e scrive un errore nella console: lo stesso ascoltatore va su «pagehide»,
#    che scatta negli stessi casi (ricarica, uscita dalla pagina).
# 2. Il campo «Filter» della barra laterale annulla sempre l'incolla (preventDefault) per gestirlo
#    da sé, e Lighthouse lo considera un campo che impedisce di incollare. L'incolla resta a DocC
#    solo se negli appunti ci sono i suoi tag (<data id="copy-data">, copiati dal campo stesso);
#    il testo normale lo incolla il browser, e DocC lo riceve con l'evento input come se fosse scritto.
SHIM = """<script>(function () {
  var add = EventTarget.prototype.addEventListener, remove = EventTarget.prototype.removeEventListener;
  function type(target, t) { return target === window && t === "unload" ? "pagehide" : t; }
  EventTarget.prototype.addEventListener = function (t, l, o) { return add.call(this, type(this, t), l, o); };
  EventTarget.prototype.removeEventListener = function (t, l, o) { return remove.call(this, type(this, t), l, o); };
  document.addEventListener("paste", function (e) {
    var t = e.target;
    if (!t || !t.classList || !t.classList.contains("filter__input")) return;
    var data = e.clipboardData && e.clipboardData.getData("text/html");
    if (!data || data.indexOf('id="copy-data"') < 0) e.stopImmediatePropagation();
  }, true);
})();</script>"""

# Ciò su cui si basano le correzioni, da cercare nei file JavaScript di DocC (site/js/*.js).
# Se un'espressione non si trova più, la correzione corrispondente probabilmente non serve più
# o va aggiornata: lo script lo segnala, ma non ferma la pubblicazione.
DOCC_CHECKS = [
    (r"""addEventListener\(\s*["']unload["']""",
     "DocC non registra più «unload» con addEventListener: la conversione in «pagehide» di SHIM "
     "non ha effetto. Se PageSpeed segnala ancora l'errore «unload» nella console, DocC lo usa "
     "in un altro modo (per esempio window.onunload) e SHIM va aggiornato; altrimenti la parte "
     "su «unload» di SHIM si può togliere."),
    (r"""["']filter__input["']""",
     "La classe «filter__input» del campo Filter non c'è più: la correzione dell'incolla di SHIM "
     "non ha effetto. Cercare il nuovo nome della classe del campo e aggiornare SHIM."),
    (r"""id=\\?["']copy-data""",
     "Il marcatore «copy-data» dei tag copiati dal campo Filter non c'è più: incollare tag copiati "
     "li inserirebbe come testo. Cercare il nuovo marcatore e aggiornare SHIM."),
    (r"""\.\$?mount\(\s*["']#app["']\s*\)""",
     "DocC non si monta più su «#app»: la regola «#app:empty ~ #copyright» di footer.html "
     "potrebbe nascondere per sempre il piè di pagina. Controllare che si veda nel sito pubblicato."),
]


# ---------------------------------------------------------------- Copyright

def read_copyright(path):
    """Restituisce (anni, titolare) dalla riga «Copyright (c) 2026 Nome» della licenza.

    Se il file manca o la riga non c'è, gli anni sono None e il titolare è AUTHOR."""
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read()
    except OSError:
        print(f"::warning::{path} non trovato: anno del copyright non indicato")
        return None, AUTHOR
    m = re.search(r"Copyright\s+(?:\(c\)|©)\s*(\d{4}(?:\s*[-–]\s*\d{4})?)\s+(.+)", text, re.I)
    if not m:
        print(f"::warning::{path}: riga del copyright non trovata: anno non indicato")
        return None, AUTHOR
    years = re.sub(r"\s*[-–]\s*", "–", m.group(1))
    return years, m.group(2).strip()


class Site:
    """I dati comuni a tutte le pagine."""

    def __init__(self, base, module, years, holder):
        self.base = base                                  # https://…/CodecLab
        self.module = module                              # codeclab
        self.docs_url = f"{base}/documentation/{module}/"
        self.software_id = self.docs_url + "#software"
        self.years, self.holder = years, holder
        self.copyright = f"© {years} {holder}" if years else f"© {holder}"

    def person(self):
        return {"@type": "Person", "@id": PERSON_ID, "name": AUTHOR, "url": OWNER_SITE + "/"}

    def copyright_data(self):
        data = {"copyrightHolder": self.person() if self.holder == AUTHOR
                else {"@type": "Person", "name": self.holder},
                "license": LICENSE_URL}
        if self.years and self.years.isdigit():
            data["copyrightYear"] = int(self.years)
        return data

    def url(self, path):
        """URL assoluto di un percorso di DocC (/documentation/codeclab/jobqueue/run())."""
        if re.match(r"^[a-z]+:", path):
            return path
        return self.base + quote("/" + path.strip("/") + "/", safe="/()!$'*+,;=:@")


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


# ---------------------------------------------------------------- JSON di DocC -> HTML

class RenderNode:
    """Una pagina di DocC letta dal suo file JSON (formato RenderNode)."""

    def __init__(self, data, site):
        self.data, self.site = data, site
        self.refs = data.get("references", {})
        meta = data.get("metadata", {})
        self.title = meta.get("title") or ""
        role = meta.get("roleHeading") or ("Article" if data.get("kind") == "article" else "")
        self.role = ROLES.get(role, role)

    # ---- testo in linea

    def inline(self, nodes, plain=False):
        out = []
        for n in nodes or []:
            t = n.get("type")
            if t == "text":
                s = n.get("text", "")
                out.append(s if plain else html.escape(s, quote=False))
            elif t == "codeVoice":
                s = n.get("code", "")
                out.append(s if plain else f"<code>{html.escape(s, quote=False)}</code>")
            elif t in ("emphasis", "strong", "newTerm", "inlineHead",
                       "subscript", "superscript", "strikethrough"):
                inner = self.inline(n.get("inlineContent"), plain)
                tag = {"emphasis": "em", "strong": "strong", "newTerm": "em", "inlineHead": "strong",
                       "subscript": "sub", "superscript": "sup", "strikethrough": "s"}[t]
                out.append(inner if plain else f"<{tag}>{inner}</{tag}>")
            elif t == "reference":
                out.append(self.reference(n, plain))
            elif t == "link":
                s = n.get("title") or n.get("destination", "")
                if plain:
                    out.append(s)
                else:
                    out.append(f'<a href="{html.escape(n.get("destination", ""))}">'
                               f"{html.escape(s, quote=False)}</a>")
            elif "inlineContent" in n:
                out.append(self.inline(n["inlineContent"], plain))
            elif "text" in n:
                s = n["text"]
                out.append(s if plain else html.escape(s, quote=False))
            # immagini, video e tipi sconosciuti: tralasciati
        return "".join(out)

    def reference(self, n, plain=False):
        ref = self.refs.get(n.get("identifier", ""), {})
        if ref.get("type") == "image":
            return ""
        if n.get("overridingTitleInlineContent"):
            label = self.inline(n["overridingTitleInlineContent"], plain)
        elif n.get("overridingTitle"):
            label = n["overridingTitle"] if plain else html.escape(n["overridingTitle"], quote=False)
        elif ref.get("titleInlineContent"):
            label = self.inline(ref["titleInlineContent"], plain)
        else:
            s = ref.get("title") or n.get("identifier", "").rsplit("/", 1)[-1]
            label = s if plain else html.escape(s, quote=False)
        url = ref.get("url")
        if plain or not url or n.get("isActive") is False:
            return label if plain or ref.get("kind") != "symbol" else f"<code>{label}</code>"
        if ref.get("kind") == "symbol":
            label = f"<code>{label}</code>"
        return f'<a href="{html.escape(self.site.url(url))}">{label}</a>'

    # ---- blocchi

    def blocks(self, nodes):
        out = []
        for n in nodes or []:
            t = n.get("type")
            if t == "paragraph":
                out.append(f"<p>{self.inline(n.get('inlineContent'))}</p>")
            elif t == "heading":
                level = min(max(int(n.get("level", 2)), 2), 6)
                text = n.get("text", "")
                out.append(f"<h{level}>{html.escape(SECTIONS.get(text, text), quote=False)}</h{level}>")
            elif t == "codeListing":
                code = "\n".join(n.get("code", []))
                out.append(f"<pre><code>{html.escape(code, quote=False)}</code></pre>")
            elif t in ("unorderedList", "orderedList"):
                tag = "ul" if t == "unorderedList" else "ol"
                items = "".join(f"<li>{self.blocks(i.get('content'))}</li>" for i in n.get("items", []))
                out.append(f"<{tag}>{items}</{tag}>")
            elif t == "aside":
                name = n.get("name") or str(n.get("style", "")).capitalize()
                name = SECTIONS.get(name, name)
                label = f"<p><strong>{html.escape(name, quote=False)}</strong></p>" if name else ""
                out.append(f"<aside>{label}{self.blocks(n.get('content'))}</aside>")
            elif t == "termList":
                items = "".join(
                    f"<dt>{self.inline(i.get('term', {}).get('inlineContent'))}</dt>"
                    f"<dd>{self.blocks(i.get('definition', {}).get('content'))}</dd>"
                    for i in n.get("items", []))
                out.append(f"<dl>{items}</dl>")
            elif t == "table":
                rows = n.get("rows", [])
                header = n.get("header") in ("row", "both")
                html_rows = []
                for r, row in enumerate(rows):
                    tag = "th" if header and r == 0 else "td"
                    cells = "".join(f"<{tag}>{self.blocks(c)}</{tag}>" for c in row)
                    html_rows.append(f"<tr>{cells}</tr>")
                out.append(f"<table>{''.join(html_rows)}</table>")
            elif t == "thematicBreak":
                out.append("<hr>")
            elif "inlineContent" in n:
                out.append(f"<p>{self.inline(n['inlineContent'])}</p>")
            elif "content" in n and isinstance(n["content"], list):
                out.append(self.blocks(n["content"]))
        return "".join(out)

    # ---- pagine generate da DocC

    def is_generated(self):
        """Vero per le pagine senza testo dell'autore: membri ereditati o sintetizzati
        e pagine che li elencano («… Implementations»)."""
        meta = self.data.get("metadata", {})
        if "::SYNTHESIZED::" in (meta.get("externalID") or ""):
            return True
        sections = self.data.get("topicSections") or []
        return (meta.get("role") == "collectionGroup" and bool(sections)
                and all(sec.get("generated") for sec in sections))

    # ---- parti della pagina

    def abstract_text(self):
        return re.sub(r"\s+", " ", self.inline(self.data.get("abstract"), plain=True)).strip()

    def hierarchy(self):
        """I riferimenti delle pagine che contengono questa, dalla principale alla più vicina."""
        paths = self.data.get("hierarchy", {}).get("paths") or [[]]
        return [i for i in paths[0] if i in self.refs]

    def parent_title(self):
        h = self.hierarchy()
        return self.refs[h[-1]].get("title") if len(h) > 1 else None

    def page_title(self):
        parts = [self.title, self.parent_title(), PRODUCT]
        return " – ".join(p for p in parts if p)

    def description(self):
        text = self.abstract_text()
        if not text:
            what = f"{self.role} {self.title}".strip()
            where = f" di {self.parent_title()}" if self.parent_title() else ""
            text = f"{what}{where}, nella documentazione del codice di {PRODUCT}."
        if len(text) > MAX_DESCRIPTION:
            text = text[:MAX_DESCRIPTION].rsplit(" ", 1)[0].rstrip(",;:.") + "…"
        return text

    def body_html(self):
        out = []
        crumbs = [f'<a href="{html.escape(self.site.url(self.refs[i]["url"]))}">'
                  f'{html.escape(self.refs[i].get("title", ""), quote=False)}</a>'
                  for i in self.hierarchy() if self.refs[i].get("url")]
        if crumbs:
            out.append(f"<p>{' › '.join(crumbs)}</p>")
        if self.role:
            out.append(f"<p>{html.escape(self.role, quote=False)}</p>")
        out.append(f"<h1>{html.escape(self.title, quote=False)}</h1>")
        if self.data.get("abstract"):
            out.append(f"<p>{self.inline(self.data['abstract'])}</p>")

        for section in self.data.get("primaryContentSections", []):
            kind = section.get("kind")
            if kind == "declarations":
                for d in section.get("declarations", []):
                    code = "".join(tok.get("text", "") for tok in d.get("tokens", []))
                    if code:
                        out.append(f"<pre><code>{html.escape(code, quote=False)}</code></pre>")
            elif kind == "parameters":
                params = section.get("parameters", [])
                if params:
                    items = "".join(f"<dt><code>{html.escape(p.get('name', ''), quote=False)}</code></dt>"
                                    f"<dd>{self.blocks(p.get('content'))}</dd>" for p in params)
                    out.append(f"<h2>Parametri</h2><dl>{items}</dl>")
            elif kind == "content":
                out.append(self.blocks(section.get("content")))

        for key, heading in (("topicSections", "Argomenti"), ("seeAlsoSections", "Vedi anche")):
            sections = self.data.get(key) or []
            if not sections:
                continue
            out.append(f"<h2>{heading}</h2>")
            for s in sections:
                title = s.get("title")
                if title:
                    out.append(f"<h3>{html.escape(SECTIONS.get(title, title), quote=False)}</h3>")
                items = []
                for ident in s.get("identifiers", []):
                    ref = self.refs.get(ident)
                    if not ref or not ref.get("url"):
                        continue
                    name = html.escape(ref.get("title", ""), quote=False)
                    if ref.get("kind") == "symbol":
                        name = f"<code>{name}</code>"
                    summary = self.inline(ref.get("abstract"))
                    items.append(f'<li><a href="{html.escape(self.site.url(ref["url"]))}">{name}</a>'
                                 + (f" – {summary}" if summary else "") + "</li>")
                if items:
                    out.append(f"<ul>{''.join(items)}</ul>")

        return "\n".join(out)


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


def head_tags(site, title, description, url, og_type, data):
    d, t, u = html.escape(description), html.escape(title), html.escape(url)
    # «</» dentro lo script chiuderebbe il tag: si scrive «<\/», che in JSON vale lo stesso
    ld = json.dumps(data, ensure_ascii=False).replace("</", "<\\/")
    return (f'<meta name="description" content="{d}">'
            f'<meta name="author" content="{html.escape(AUTHOR)}">'
            f'<meta name="copyright" content="{html.escape(site.copyright)}">'
            f'<link rel="canonical" href="{u}">'
            f'<meta property="og:type" content="{og_type}">'
            f'<meta property="og:title" content="{t}">'
            f'<meta property="og:description" content="{d}">'
            f'<meta property="og:url" content="{u}">'
            f'<meta property="og:locale" content="it_IT">'
            f'<meta name="twitter:card" content="summary">'
            f'<meta name="twitter:site" content="@gius_macario">'
            f'<script type="application/ld+json">{ld}</script>')


def main_page_data(site, description):
    data = {
        "@context": "https://schema.org",
        "@type": "SoftwareApplication",
        "@id": site.software_id,
        "name": PRODUCT,
        "description": description,
        "url": site.docs_url,
        "inLanguage": "it",
        "applicationCategory": "MultimediaApplication",
        "operatingSystem": "macOS 26 or later",
        "softwareRequirements": "FFmpeg",
        "downloadUrl": REPO + "/releases/latest",
        "offers": {"@type": "Offer", "price": 0},
        "author": site.person(),
        "sameAs": [REPO],
    }
    data.update(site.copyright_data())
    return data


def page_data(site, node, description, url):
    data = {
        "@context": "https://schema.org",
        "@type": "TechArticle",
        "headline": node.page_title(),
        "name": node.title,
        "description": description,
        "url": url,
        "inLanguage": "it",
        "author": site.person(),
        "isPartOf": {"@type": "SoftwareApplication", "@id": site.software_id,
                     "name": PRODUCT, "url": site.docs_url},
    }
    data.update(site.copyright_data())
    return data


def read_footer(path, years):
    """footer.html con l'anno della licenza, diviso in (stili per <head>, HTML per <body>).

    Se il file manca restituisce ("", "")."""
    try:
        with open(path, encoding="utf-8") as f:
            content = f.read()
    except OSError:
        print(f"::warning::{path} non trovato: piè di pagina non aggiunto")
        return "", ""
    content = re.sub(r"<!--.*?-->", "", content, flags=re.S).strip()
    # senza anno resta «© Giuseppe Macario»
    content = re.sub(re.escape(YEAR_PLACEHOLDER) + ("" if years else r"\s*"),
                     lambda m: years or "", content)
    styles = "".join(re.findall(r"<style\b.*?</style>", content, flags=re.S))
    body = re.sub(r"<style\b.*?</style>", "", content, flags=re.S).strip()
    return styles, body


def patch_shell(page, title, head, body_html, footer):
    """Restituisce (pagina modificata, avvisi). Ogni modifica è indipendente dalle altre.

    Con body_html None il blocco <noscript> resta com'è."""
    warnings = []

    page, n = re.subn(r"<html\b[^>]*>", '<html lang="it">', page, count=1)
    if not n:
        warnings.append("tag <html> non trovato: lingua non impostata")

    # dopo <meta charset> (che HTML vuole entro i primi 1024 byte), altrimenti subito dopo <head>
    page, n = re.subn(r"<meta\s+charset=[^>]*>", lambda m: m.group(0) + SHIM, page, count=1, flags=re.I)
    if not n:
        page, n = re.subn(r"<head\b[^>]*>", lambda m: m.group(0) + SHIM, page, count=1)
    if not n:
        warnings.append("<head> non trovato: correzioni per unload e incolla non aggiunte")

    page, n = re.subn(r"<title>.*?</title>", lambda m: f"<title>{html.escape(title)}</title>" + head,
                      page, count=1, flags=re.S)
    if not n:
        warnings.append("<title> non trovato: titolo, descrizione e dati strutturati non aggiunti")

    if body_html is not None:
        fallback = f"<noscript><div>{body_html}</div></noscript>"
        page, n = re.subn(r"<noscript>.*?</noscript>", lambda m: fallback, page, count=1, flags=re.S)
        if not n:
            page, n = re.subn(r"(<body\b[^>]*>)", lambda m: m.group(1) + fallback, page, count=1)
            if not n:
                warnings.append("<body> non trovato: testo per i motori di ricerca non aggiunto")

    # il piè di pagina: gli stili in <head>, l'HTML fuori da <div id="app">
    styles, footer_html = footer
    if styles:
        page, n = re.subn(r"</head>", lambda m: styles + "</head>", page, count=1)
        if not n:
            warnings.append("</head> non trovato: stile del piè di pagina non aggiunto")
    if footer_html:
        page, n = re.subn(r"</body>", lambda m: footer_html + "</body>", page, count=1)
        if not n:
            warnings.append("</body> non trovato: piè di pagina non aggiunto")
    return page, warnings


def rewrite(path, transform):
    """Applica transform al contenuto del file; restituisce gli avvisi."""
    with open(path, encoding="utf-8") as f:
        page = f.read()
    page, warnings = transform(page)
    with open(path, "w", encoding="utf-8") as f:
        f.write(page)
    return warnings


def refine_main_page(site, site_dir, catalog, footer):
    with open(catalog, encoding="utf-8") as f:
        _, abstract, body_html = markdown_to_html(f.read())
    shell = os.path.join(site_dir, "documentation", site.module, "index.html")
    if not os.path.isfile(shell):
        print(f"::warning::{shell} non trovato: pagina principale della documentazione non rifinita")
        return
    head = head_tags(site, TITLE, abstract, site.docs_url, "website", main_page_data(site, abstract))
    body = body_html
    warnings = rewrite(shell, lambda p: patch_shell(p, TITLE, head, body, footer))
    for w in warnings:
        print(f"::warning::{shell}: {w}")
    print(f"documentation/{site.module}/index.html: rifinita"
          + (f" con {len(warnings)} avvisi" if warnings else ""))


def refine_other_pages(site, site_dir, footer):
    """Rifinisce tutte le pagine sotto documentation/<modulo>/ tranne la principale."""
    root = os.path.join(site_dir, "documentation", site.module)
    done, hidden, problems = 0, 0, []
    for dirpath, _, files in os.walk(root):
        if "index.html" not in files or os.path.samefile(dirpath, root):
            continue
        rel = os.path.relpath(dirpath, os.path.join(site_dir, "documentation"))   # codeclab/jobqueue
        shell = os.path.join(dirpath, "index.html")
        json_path = os.path.join(site_dir, "data", "documentation", rel + ".json")
        try:
            with open(json_path, encoding="utf-8") as f:
                node = RenderNode(json.load(f), site)
            if not node.title:
                raise ValueError("titolo mancante nel JSON")
            title = node.page_title()
            if node.is_generated():
                # fuori dai risultati di ricerca: niente descrizione, testo né dati strutturati
                head = (NOINDEX + f'<meta name="author" content="{html.escape(AUTHOR)}">'
                        f'<meta name="copyright" content="{html.escape(site.copyright)}">')
                body = None
                hidden += 1
            else:
                url = site.url("documentation/" + rel.replace(os.sep, "/"))
                description = node.description()
                head = head_tags(site, title, description, url, "article",
                                 page_data(site, node, description, url))
                body = node.body_html()
                done += 1
            warnings = rewrite(shell, lambda p: patch_shell(p, title, head, body, footer))
            problems += [f"{shell}: {w}" for w in warnings]
        except (OSError, ValueError, KeyError, TypeError, AttributeError) as e:
            problems.append(f"{shell}: non rifinita ({type(e).__name__}: {e})")

    for p in problems[:10]:
        print(f"::warning::{p}")
    if len(problems) > 10:
        print(f"::warning::altri {len(problems) - 10} avvisi non mostrati")
    print(f"altre pagine: {done} rifinite, {hidden} generate da DocC (noindex), "
          f"{len(problems)} avvisi")


def check_docc_assumptions(site_dir):
    """Avvisa se nei file JavaScript di DocC manca qualcosa su cui si basano le correzioni."""
    js_dir = os.path.join(site_dir, "js")
    try:
        names = [n for n in os.listdir(js_dir) if n.endswith(".js")]
    except OSError:
        names = []
    if not names:
        print(f"::warning::{js_dir}: nessun file JavaScript di DocC: correzioni non verificate")
        return
    code = []
    for name in names:
        with open(os.path.join(js_dir, name), encoding="utf-8", errors="replace") as f:
            code.append(f.read())
    code = "\n".join(code)
    missing = [message for pattern, message in DOCC_CHECKS if not re.search(pattern, code)]
    for message in missing:
        print(f"::warning title=Correzioni a DocC::{message}")
    print(f"correzioni a DocC: {len(DOCC_CHECKS) - len(missing)} di {len(DOCC_CHECKS)} verificate"
          + (f", {len(missing)} da controllare" if missing else ""))


def main():
    if len(sys.argv) not in (4, 5):
        sys.exit(__doc__)
    site_dir, base, catalog = sys.argv[1], sys.argv[2].rstrip("/"), sys.argv[3]
    license_path = sys.argv[4] if len(sys.argv) == 5 else "LICENSE"

    with open(catalog, encoding="utf-8") as f:
        title, abstract, _ = markdown_to_html(f.read())
    module = (title or "").strip().lower()
    if not module or not abstract:
        sys.exit(f"{catalog}: servono un titolo (# ``Modulo``) e un primo paragrafo (il riassunto).")

    years, holder = read_copyright(license_path)
    site = Site(base, module, years, holder)

    docs_path = f"documentation/{module}/"
    with open(os.path.join(site_dir, "index.html"), "w", encoding="utf-8") as f:
        f.write(redirect_page(docs_path, site.docs_url))
    print(f"index.html: reindirizzamento a {docs_path}")

    footer = read_footer(os.path.join(os.path.dirname(catalog), "footer.html"), years)
    refine_main_page(site, site_dir, catalog, footer)
    refine_other_pages(site, site_dir, footer)
    check_docc_assumptions(site_dir)


if __name__ == "__main__":
    main()
