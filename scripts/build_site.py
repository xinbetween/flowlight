#!/usr/bin/env python3
"""Builds the static site in docs/ (GitHub Pages) from site/.

  site/site.css            shared stylesheet    → docs/assets/site.css
  site/partials/*.html     header and footer, included on every page
  site/pages/*.html        English pages; a leading <!-- key: value --> block sets title, description, path, nav
  site/pages/<lang>/*.html translations of those pages, same file name, served under /<lang>/
  site/i18n/<lang>.json    the strings in the header, footer and 404 page, keyed the same in every language

English stays at the root, so every URL that is already indexed keeps working. A translation of
site/pages/docs.html placed at site/pages/ja/docs.html is published at /ja/docs/, and adding a language
means adding those files — nothing here lists the languages.

Placeholders: {{root}} (relative path to the site root, for assets), {{link:<page>}} (relative link to that
page in the current language, falling back to English where there is no translation), {{t:<key>}} (a string
from site/i18n), {{langpicker}}, {{repo}}, {{dmg}}, {{version}}, {{year}}, {{agents}}, {{providers}},
{{alerts}} (counted from the Swift source, so they can't drift), {{current:<nav>}} (aria-current on the
active nav link). Also writes sitemap.xml, robots.txt, llms.txt, llms-full.txt and 404.html, and
build/site-preview/index.html (self-contained home page).
"""
import os, re, sys, html, json, pathlib, hashlib, subprocess, tempfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
SITE, OUT = ROOT / "site", ROOT / "docs"
OFFICIAL_PACK_SOURCE = SITE / "packs/v1/official.json"
OFFICIAL_PACK_OUTPUT = OUT / "packs/v1/official.json"
OFFICIAL_PACK_PROVENANCE_SOURCE = SITE / "packs/v1/provenance"
OFFICIAL_PACK_PROVENANCE_OUTPUT = OUT / "packs/v1/provenance"
DOMAIN = "https://flowlight.xinbetween.com"
OFFICIAL_PACK_PROVENANCE_URL = f"{DOMAIN}/packs/v1/provenance/"
ADVISORY_CATALOG_SOURCE = SITE / "advisories/v1/catalog.json"
ADVISORY_CATALOG_OUTPUT = OUT / "advisories/v1/catalog.json"
ADVISORY_CATALOG_BUNDLED = ROOT / "Flowlight/Resources/Advisories/advisories.json"
ADVISORY_CATALOG_URL = f"{DOMAIN}/advisories/v1/catalog.json"
REQUIRED_PROVENANCE_PACK_IDS = {"official.advertising", "official.advertising-aggressive"}
REPO = os.environ.get("GITHUB_REPO", "xinbetween/flowlight")
DMG = f"https://github.com/{REPO}/releases/latest/download/Flowlight.dmg"
VERSION = re.search(r'MARKETING_VERSION:\s*"([^"]+)"', (ROOT / "project.yml").read_text()).group(1)
RELEASES_SOURCE = SITE / "pages/releases.html"
release_match = re.search(
    rf'<h2>{re.escape(VERSION)}</h2><time datetime="(\d{{4}}-\d{{2}}-\d{{2}})">',
    RELEASES_SOURCE.read_text(),
)
if not release_match:
    sys.exit(f"site/pages/releases.html has no dated release entry for {VERSION}")
SOURCE_DATE = release_match.group(1)


def provenance_publication_files(directory):
    if not directory.is_dir():
        return set()
    return {
        path.relative_to(directory).as_posix()
        for path in directory.rglob("*")
        if path.is_file() or path.is_symlink()
    }


def stale_provenance_paths(directory, expected_names):
    return [
        directory / name
        for name in sorted(provenance_publication_files(directory) - expected_names)
    ]


def display_path(path, root=ROOT):
    try:
        return path.relative_to(root)
    except ValueError:
        return path


def prepare_official_pack_publication(
    catalog_source=OFFICIAL_PACK_SOURCE,
    catalog_output=OFFICIAL_PACK_OUTPUT,
    provenance_source=OFFICIAL_PACK_PROVENANCE_SOURCE,
    provenance_output=OFFICIAL_PACK_PROVENANCE_OUTPUT,
    root=ROOT,
):
    """Read and validate every signed-catalog output before publication starts."""
    if catalog_source.is_symlink() or not catalog_source.is_file():
        sys.exit(f"{display_path(catalog_source, root)} is missing or is not a regular file")
    official_pack = catalog_source.read_bytes()

    try:
        catalog = json.loads(official_pack)
        packs = catalog["payload"]["packs"]
        sources_by_id = {
            pack["manifest"]["id"]: pack["manifest"]["source"]
            for pack in packs
        }
    except (KeyError, TypeError, json.JSONDecodeError, UnicodeDecodeError) as error:
        sys.exit(f"{display_path(catalog_source, root)} has no readable provenance references: {error}")
    missing = REQUIRED_PROVENANCE_PACK_IDS - set(sources_by_id)
    if missing:
        sys.exit(
            f"{display_path(catalog_source, root)} is missing provenance-bound Advertising packs: "
            + ", ".join(sorted(missing))
        )
    unbound = sorted(
        pack_id for pack_id in REQUIRED_PROVENANCE_PACK_IDS
        if not isinstance(sources_by_id[pack_id], str)
        or not sources_by_id[pack_id].startswith(OFFICIAL_PACK_PROVENANCE_URL)
    )
    if unbound:
        sys.exit(
            f"{display_path(catalog_source, root)} has Advertising packs without content-addressed provenance: "
            + ", ".join(unbound)
        )
    provenance_names = {
        source.removeprefix(OFFICIAL_PACK_PROVENANCE_URL)
        for source in sources_by_id.values()
        if isinstance(source, str) and source.startswith(OFFICIAL_PACK_PROVENANCE_URL)
    }
    invalid_names = sorted(name for name in provenance_names if not re.fullmatch(r"[0-9a-f]{64}\.json", name))
    if invalid_names:
        sys.exit(
            f"{display_path(catalog_source, root)} has unsafe provenance paths: "
            + ", ".join(invalid_names)
        )

    if catalog_output.is_symlink() or (catalog_output.exists() and not catalog_output.is_file()):
        sys.exit(f"{display_path(catalog_output, root)} is not a regular file")
    for directory in (catalog_output.parent, provenance_output):
        if directory.is_symlink() or (directory.exists() and not directory.is_dir()):
            sys.exit(f"{display_path(directory, root)} is not a regular directory")
    if provenance_source.is_symlink() or not provenance_source.is_dir():
        sys.exit(f"{display_path(provenance_source, root)} is missing or is not a regular directory")

    referenced_names = provenance_names
    source_names = provenance_publication_files(provenance_source)
    missing_source = referenced_names - source_names
    if missing_source:
        paths = "\n".join(f"  {name}" for name in sorted(missing_source))
        sys.exit("signed catalog provenance is missing from the immutable source archive:\n" + paths)

    # Content-addressed provenance is an append-only public archive. Old signed and cached catalogs keep referring to
    # earlier names, so a new catalog may add a file but must never require deleting an older valid file.
    provenance_names = source_names
    invalid_archive_names = sorted(
        name for name in provenance_names
        if not re.fullmatch(r"[0-9a-f]{64}\.json", name)
    )
    if invalid_archive_names:
        sys.exit(
            f"{display_path(provenance_source, root)} has unsafe archive paths: "
            + ", ".join(invalid_archive_names)
        )
    stale_output = stale_provenance_paths(provenance_output, provenance_names)
    if stale_output:
        paths = "\n".join(f"  {display_path(path, root)}" for path in stale_output)
        sys.exit("docs provenance exists outside the immutable source archive; restore or audit it before rebuilding:\n"
                 + paths)

    provenance_bytes = {}
    for name in sorted(provenance_names):
        source = provenance_source / name
        if source.is_symlink() or not source.is_file():
            sys.exit(f"{display_path(source, root)} is missing or is not a regular file")
        content = source.read_bytes()
        if hashlib.sha256(content).hexdigest() != source.stem:
            sys.exit(f"{display_path(source, root)} does not match its content-addressed filename")
        try:
            json.loads(content)
        except (json.JSONDecodeError, UnicodeDecodeError) as error:
            sys.exit(f"{display_path(source, root)} is not readable JSON: {error}")

        target = provenance_output / name
        if target.is_symlink() or (target.exists() and not target.is_file()):
            sys.exit(f"{display_path(target, root)} is not a regular file")
        provenance_bytes[name] = content

    return official_pack, provenance_bytes, stale_output


def fsync_directory(directory):
    descriptor = os.open(directory, os.O_RDONLY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def atomic_publish(publications, replace=os.replace):
    """Stage every file beside its destination, then replace each destination atomically."""
    staged = []
    try:
        for target, content in publications:
            target.parent.mkdir(parents=True, exist_ok=True)
            descriptor, temporary = tempfile.mkstemp(prefix=f".{target.name}.", dir=target.parent)
            staged.append((pathlib.Path(temporary), target))
            with os.fdopen(descriptor, "wb") as output:
                os.fchmod(output.fileno(), (target.stat().st_mode & 0o777) if target.exists() else 0o644)
                output.write(content)
                output.flush()
                os.fsync(output.fileno())

        for temporary, target in staged:
            replace(temporary, target)
        for directory in {target.parent for _, target in staged}:
            fsync_directory(directory)
    finally:
        for temporary, _ in staged:
            try:
                temporary.unlink()
            except FileNotFoundError:
                pass


def publish_official_pack_outputs(
    catalog_source=OFFICIAL_PACK_SOURCE,
    catalog_output=OFFICIAL_PACK_OUTPUT,
    provenance_source=OFFICIAL_PACK_PROVENANCE_SOURCE,
    provenance_output=OFFICIAL_PACK_PROVENANCE_OUTPUT,
    root=ROOT,
    replace=os.replace,
):
    official_pack, provenance_bytes, _ = prepare_official_pack_publication(
        catalog_source, catalog_output, provenance_source, provenance_output, root
    )
    # Publish the complete append-only provenance archive before the catalog. If the catalog swap fails, the previous
    # catalog still resolves; if it succeeds, both current and historical catalog references remain available.
    atomic_publish(
        [(provenance_output / name, content) for name, content in provenance_bytes.items()],
        replace=replace,
    )
    atomic_publish([(catalog_output, official_pack)], replace=replace)
    return official_pack, provenance_bytes


def publish_advisory_catalog_output(
    catalog_source=ADVISORY_CATALOG_SOURCE,
    catalog_output=ADVISORY_CATALOG_OUTPUT,
    bundled_catalog=ADVISORY_CATALOG_BUNDLED,
    root=ROOT,
    replace=os.replace,
):
    """Publish the exact signed advisory envelope without re-encoding it."""
    for path in (catalog_source, bundled_catalog):
        if path.is_symlink() or not path.is_file():
            sys.exit(f"{display_path(path, root)} is missing or is not a regular file")
    catalog = catalog_source.read_bytes()
    if catalog != bundled_catalog.read_bytes():
        sys.exit(f"{display_path(catalog_source, root)} differs from {display_path(bundled_catalog, root)}")
    atomic_publish([(catalog_output, catalog)], replace=replace)
    return catalog


def counts():
    """Numbers the site quotes, read from the source that defines them.

    They were written by hand once and were wrong within two releases — the home page claimed 25 providers where
    the docs said 24 and the catalogue named 24. A count nobody has to remember to update can't drift.
    """
    catalog = (ROOT / "Shared/AgentCatalog.swift").read_text()
    providers = re.search(r"static let providers.*?= \[(.*?)\n    \]", catalog, re.S).group(1)
    engine = (ROOT / "Flowlight/Analysis/AnomalyEngine.swift").read_text()
    kinds = re.search(r"enum Kind: String.*?\{(.*?)\n    \}", engine, re.S).group(1)
    return {
        "agents": str(len(re.findall(r'KnownAgent\(name: "', catalog))),
        "providers": str(len({name for _, name in re.findall(r'\("([^"]+)",\s*"([^"]+)"\)', providers)})),
        "alerts": str(len(re.findall(r'case \w+ = "', kinds))),
    }


COUNTS = counts()
YEAR = SOURCE_DATE[:4]
# The fonts are in site.css and served from this domain, so a page needs no third-party stylesheet and makes
# no request to Google to render itself. See the @font-face block at the top of site/site.css.
FONTS = ""

GLOBE = ('<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" aria-hidden="true">'
         '<circle cx="12" cy="12" r="9"/><path d="M3 12h18M12 3c2.5 2.6 2.5 15.4 0 18M12 3c-2.5 2.6-2.5 15.4 0 18"/></svg>')


# ---- Languages and their strings -------------------------------------------------------------------------
#
# The set of languages is the set of directories under site/pages/, and each one's own name is a string in its
# own file. Nothing in this script names a language, so adding one is adding files.

def languages():
    extra = sorted(p.name for p in (SITE / "pages").iterdir()
                   if p.is_dir() and not p.name.startswith(".") and any(p.glob("*.html")))
    return ["en"] + extra


def strings(langs):
    table = {}
    for lang in langs:
        path = SITE / "i18n" / f"{lang}.json"
        if not path.exists():
            if lang == "en":
                sys.exit("site/i18n/en.json is missing: it holds the English header, footer and 404 strings.")
            sys.exit(f"site/pages/{lang}/ exists but site/i18n/{lang}.json does not. "
                     f"Copy site/i18n/en.json, translate the values, and keep the keys.")
        table[lang] = json.loads(path.read_text())
    missing = {lang: sorted(set(table["en"]) - set(v)) for lang, v in table.items()}
    for lang, keys in missing.items():
        if keys:
            print(f"  ! {lang}: {len(keys)} string(s) not translated, English used: {', '.join(keys)}")
    # The copy button's two labels end up inside a JavaScript string literal in the footer.
    for lang, v in table.items():
        for key in ("copy.copy", "copy.copied"):
            if '"' in v.get(key, ""):
                sys.exit(f'site/i18n/{lang}.json: {key} cannot contain a double quote.')
    return table


# ---- Paths and links -------------------------------------------------------------------------------------

def up(path):
    """The relative path from a published page back to the site root: the {{root}} every page already uses."""
    return "../" * len([s for s in path.strip("/").split("/") if s])


def href(frm, to):
    """A relative href from one published page to another, by way of the site root.

    Going through the root rather than computing the shortest path keeps the English pages byte-for-byte what
    they were when every link was written as {{root}}docs/, and it is the same arithmetic in every language.
    """
    return up(frm) + (to.strip("/") + "/" if to.strip("/") else "")


def localized(path, lang):
    return path if lang == "en" else f"/{lang}" + path


def front_matter(text):
    m = re.match(r"\s*<!--(.*?)-->\s*", text, re.S)
    meta = dict(line.split(":", 1) for line in m.group(1).strip().splitlines() if ":" in line)
    return {k.strip(): v.strip() for k, v in meta.items()}, text[m.end():]


def fill(text, ctx):
    # Hyphens allowed in all three names, not just in {{link:}}. A nav called `threat-model` matched the link
    # pattern and neither of these, so the header printed the placeholder itself — on all 51 pages, in every
    # language, with the translated label sitting unreachable in the string table.
    text = re.sub(r"\{\{current:([\w.-]+)\}\}", lambda m: ' aria-current="page"' if m.group(1) == ctx["nav"] else "", text)
    text = re.sub(r"\{\{t:([\w.-]+)\}\}", lambda m: ctx["strings"][m.group(1)], text)
    # On its own line in the header, so a site in one language has no blank line where it would go.
    pick = ctx.get("langpicker", "")
    text = re.sub(r"\n[ \t]*\{\{langpicker\}\}", ("\n    " + pick) if pick else "", text)
    text = re.sub(r"\{\{link:([\w-]+)\}\}", lambda m: ctx["links"][m.group(1)], text)
    for k, v in {"root": ctx["root"], "repo": REPO, "dmg": DMG, "version": VERSION, "year": YEAR, **COUNTS}.items():
        text = text.replace("{{%s}}" % k, v)
    # Screenshots keep their names across updates; a content hash makes caches fetch the new image.
    text = re.sub(r'(assets/screenshots/[\w-]+\.png)"', lambda m: f'{m.group(1)}?v={asset_hash(m.group(1))}"', text)
    return stamp_dimensions(text)


def png_size(path):
    """Width and height from a PNG's IHDR, without a dependency."""
    head = pathlib.Path(path).read_bytes()[16:24]
    return int.from_bytes(head[:4], "big"), int.from_bytes(head[4:], "big")


def stamp_dimensions(text):
    """Set every screenshot's width and height from the file itself.

    `.frame img` is `width: 100%; height: auto`, so these attributes do one job: give the browser the aspect
    ratio to reserve space with before the image arrives. Hand-written, they rot the first time anyone
    re-captures a screen at a different size, and then every image on the page jumps as it loads — which is
    what they were added to prevent. Screenshots are captured at 2x, so the attributes are half the real size.
    """
    def one(match):
        tag, name = match.group(0), match.group(1)
        real = png_size(OUT / f"assets/screenshots/{name}")
        if not real[0] or not real[1]:
            return tag
        for attr, value in (("width", real[0] // 2), ("height", real[1] // 2)):
            tag = (re.sub(rf'\b{attr}="\d+"', f'{attr}="{value}"', tag) if f'{attr}="' in tag
                   else tag.replace("<img", f'<img {attr}="{value}"', 1))
        return tag

    return re.sub(r'<img[^>]*assets/screenshots/([\w-]+\.png)[^>]*>', one, text)


def last_changed(*paths):
    """The newest committed date among a page's inputs, bounded by the release source date.

    A page is almost always rebuilt *before* the commit that changes it, so asking git alone answers with the
    previous commit's date, and the same build run after committing answers with the release date. The site is then
    permanently one rebuild behind itself and CI fails on a one-line sitemap diff that nobody can see the cause
    of. An edited input therefore uses the dated release entry. Every page also embeds the version from project.yml,
    so a release bump is a real modification even when that page's own source is not. The release date is also the
    deterministic fallback when Git metadata is unavailable; filesystem mtimes must never affect published bytes.
    """
    try:
        arguments = [str(path) for path in paths]
        dirty = subprocess.run(["git", "status", "--porcelain", "--", *arguments],
                               cwd=ROOT, capture_output=True, text=True, timeout=10)
        if dirty.returncode == 0 and dirty.stdout.strip():
            return SOURCE_DATE
        dates = []
        for path in paths:
            out = subprocess.run(["git", "log", "-1", "--format=%cs", "--", str(path)],
                                 cwd=ROOT, capture_output=True, text=True, timeout=10)
            if out.returncode == 0 and out.stdout.strip():
                dates.append(out.stdout.strip())
        if dates:
            return min(max(dates), SOURCE_DATE)
    except Exception:
        pass
    return SOURCE_DATE

def asset_hash(rel):
    return hashlib.sha256((OUT / rel).read_bytes()).hexdigest()[:8]

def structured_data(meta, body, lang="en", docs_url=f"{DOMAIN}/docs/#install"):
    """JSON-LD for one page.

    Only things that are true: no ratings, no review counts, no author names the repository can't back up.
    Invented structured data is both a Google penalty and a lie told in a machine-readable format.
    """
    path, title, desc = meta["path"], meta["title"], meta["description"]
    home = DOMAIN + localized("/", lang)
    tag = "" if lang == "en" else f"-{lang}"
    site = {"@type": "WebSite", "@id": f"{DOMAIN}/#website{tag}", "url": home, "name": "Flowlight",
            "inLanguage": lang, "publisher": {"@id": f"{DOMAIN}/#publisher"}}
    publisher = {"@type": "Organization", "@id": f"{DOMAIN}/#publisher", "name": "xinbetween",
                 "url": f"{DOMAIN}/", "logo": f"{DOMAIN}/assets/icon.png",
                 "sameAs": [f"https://github.com/{REPO}"]}
    page = {"@type": "WebPage", "@id": f"{DOMAIN}{path}#webpage", "url": f"{DOMAIN}{path}",
            "name": title, "description": desc, "inLanguage": lang, "isPartOf": {"@id": site["@id"]}}
    if meta.get("source"):
        page["dateModified"] = last_changed(meta["source"], ROOT / "project.yml")

    graph = [site, publisher, page]

    if path == localized("/", lang):
        app_id = f"{DOMAIN}/#app{tag}"
        page["mainEntity"] = {"@id": app_id}
        graph.append({
            "@type": "SoftwareApplication", "@id": app_id, "name": "Flowlight",
            "description": desc, "url": home, "applicationCategory": "SecurityApplication",
            "applicationSubCategory": "Network monitor", "operatingSystem": "macOS 15 or later",
            "softwareVersion": VERSION, "downloadUrl": DMG, "installUrl": docs_url,
            "image": f"{DOMAIN}/assets/social-card.png", "screenshot": f"{DOMAIN}/assets/screenshots/agents.png",
            "license": "https://www.gnu.org/licenses/gpl-3.0.html",
            "isAccessibleForFree": True, "publisher": {"@id": f"{DOMAIN}/#publisher"},
            "offers": {"@type": "Offer", "price": "0", "priceCurrency": "USD",
                       "availability": "https://schema.org/InStock"},
        })
    else:
        graph.append({"@type": "BreadcrumbList", "itemListElement": [
            {"@type": "ListItem", "position": 1, "name": "Flowlight", "item": home},
            {"@type": "ListItem", "position": 2, "name": title, "item": f"{DOMAIN}{path}"}]})

    faq = faq_entries(body)
    if faq:
        graph.append({"@type": "FAQPage", "@id": f"{DOMAIN}{path}#faq", "mainEntity": [
            {"@type": "Question", "name": q,
             "acceptedAnswer": {"@type": "Answer", "text": a}} for q, a in faq]})

    return ('<script type="application/ld+json">'
            + json.dumps({"@context": "https://schema.org", "@graph": graph}, ensure_ascii=False)
            + "</script>")

def faq_entries(markup):
    """The questions and answers already on the page, read back out of its own markup.

    Written from the page rather than kept in a second list, because a second list is a list that goes stale.
    """
    block = re.search(r'<h2 id="faq".*?<dl>(.*?)</dl>', markup, re.S)
    if not block:
        return []
    pairs = re.findall(r"<dt>(.*?)</dt>\s*<dd>(.*?)</dd>", block.group(1), re.S)
    return [(plain(q), plain(a)) for q, a in pairs]

def plain(markup):
    text = re.sub(r"<[^>]+>", "", markup)
    return html.unescape(re.sub(r"\s+", " ", text)).strip()

def document(meta, body, root, css_href, inline_css=None, index=True, lang="en", locale="en", alt="",
             alternate_locales=(), docs_url=f"{DOMAIN}/docs/#install"):
    title, desc, path = meta["title"], meta["description"], meta["path"]
    style = f"<style>{inline_css}</style>" if inline_css else f'<link rel="stylesheet" href="{css_href}">'
    # A page that isn't a destination shouldn't be one in search results either.
    robots = "" if index else '<meta name="robots" content="noindex, follow">\n'
    canonical = f'<link rel="canonical" href="{DOMAIN}{path}">\n' if index else ""
    locale_alternates = "".join(f'<meta property="og:locale:alternate" content="{value}">\n' for value in alternate_locales)
    return f"""<!doctype html>
<html lang="{lang}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<title>{html.escape(title)}</title>
<meta name="description" content="{html.escape(desc)}">
{robots}{canonical}{alt}<meta property="og:type" content="website">
<meta property="og:site_name" content="Flowlight">
<meta property="og:locale" content="{locale}">
{locale_alternates}<meta property="og:title" content="{html.escape(title)}">
<meta property="og:description" content="{html.escape(desc)}">
<meta property="og:url" content="{DOMAIN}{path}">
<meta property="og:image" content="{DOMAIN}/assets/social-card.png">
<meta property="og:image:type" content="image/png">
<meta property="og:image:width" content="1200">
<meta property="og:image:height" content="630">
<meta property="og:image:alt" content="Flowlight — application-aware network monitoring for macOS, with focused visibility into AI agents">
<meta name="twitter:card" content="summary_large_image">
<meta name="twitter:title" content="{html.escape(title)}">
<meta name="twitter:description" content="{html.escape(desc)}">
<meta name="twitter:image" content="{DOMAIN}/assets/social-card.png">
<meta name="twitter:image:alt" content="Flowlight — application-aware network monitoring for macOS, with focused visibility into AI agents">
<meta name="theme-color" content="#f4f5f8" media="(prefers-color-scheme: light)">
<meta name="theme-color" content="#0d0f16" media="(prefers-color-scheme: dark)">
<link rel="icon" href="{root}assets/icon.png">
<link rel="apple-touch-icon" href="{root}assets/apple-touch-icon.png">
{FONTS}
{style}
{structured_data(meta, body, lang, docs_url)}
</head>
<body>
{body}
</body>
</html>
"""


def picker(langs, table, current, targets):
    """The language menu for one page.

    A language whose translation of this page doesn't exist yet links to its home page rather than being hidden:
    the reader asked for that language, and its home page is the nearest true answer.
    """
    if len(langs) < 2:
        return ""
    label = table[current].get("nav.language", table["en"]["nav.language"])
    items = []
    for lang in langs:
        name = table[lang].get("lang.name", lang)
        code = table[lang].get("lang.html", lang)
        if lang == current:
            items.append(f'<span lang="{code}" aria-current="true">{name}</span>')
        else:
            items.append(f'<a href="{targets[lang]}" hreflang="{code}" lang="{code}">{name}</a>')
    here_name = table[current].get("lang.name", current)
    # A chevron rather than the disclosure marker browsers draw: it has to read as one more item in the nav.
    chevron = ('<svg class="lang-chevron" viewBox="0 0 12 12" aria-hidden="true">'
               '<path d="M3 4.5 6 7.5 9 4.5" fill="none" stroke="currentColor" stroke-width="1.5" '
               'stroke-linecap="round" stroke-linejoin="round"/></svg>')
    # The row is a span inside the summary, not the summary itself: Safari stops honouring
    # `::-webkit-details-marker` once the summary is a flex container, and draws its triangle anyway.
    return (f'<details class="lang">\n'
            f'      <summary aria-label="{label}" title="{label}"><span class="lang-current">{GLOBE}'
            f'<span class="lang-name">{here_name}</span>{chevron}</span></summary>\n'
            f'      <div class="lang-menu">{"".join(items)}</div>\n'
            f'    </details>')


def build():
    official_pack, provenance_bytes = publish_official_pack_outputs()
    advisory_catalog = publish_advisory_catalog_output()

    css = (SITE / "site.css").read_text()
    # The stylesheet is one URL that never changes name, so a browser and the Pages CDN both keep serving the
    # copy they have: a restyle can ship and still look exactly as it did. The screenshots already carry a
    # content hash for this reason; the CSS needs one more than they do.
    css_version = hashlib.sha256(css.encode()).hexdigest()[:8]
    header, footer = (SITE / "partials" / "header.html").read_text(), (SITE / "partials" / "footer.html").read_text()
    (OUT / "assets").mkdir(parents=True, exist_ok=True)
    (OUT / "assets" / "site.css").write_text(css)

    langs = languages()
    table = strings(langs)
    order = ["en"] + sorted((l for l in langs if l != "en"), key=lambda l: table[l].get("lang.name", l))

    # Every page, in every language it exists in, keyed by the English file it translates.
    english = {src.stem: front_matter(src.read_text()) + (src,) for src in sorted((SITE / "pages").glob("*.html"))}
    sources = {}          # (stem, lang) → (meta, body, source file)
    for stem, (meta, body, src) in english.items():
        sources[(stem, "en")] = (dict(meta, source=src, path=meta["path"]), body, src)
    for lang in langs[1:]:
        for src in sorted((SITE / "pages" / lang).glob("*.html")):
            if src.stem not in english:
                sys.exit(f"{src.relative_to(ROOT)} translates no page: site/pages/{src.stem}.html does not exist.")
            meta, body = front_matter(src.read_text())
            base = english[src.stem][0]
            meta = dict(base, **meta)                       # title and description from the translation, nav from English
            meta["path"] = localized(base["path"], lang)    # never from the translation, so it can't be wrong
            meta["source"] = src
            sources[(src.stem, lang)] = (meta, body, src)

    def where(stem, lang):
        """The published path of a page in a language, falling back to English."""
        return sources[(stem, lang if (stem, lang) in sources else "en")][0]["path"]

    pages = []
    for lang in order:
        for stem in english:
            if (stem, lang) not in sources:
                continue
            meta, body, src = sources[(stem, lang)]
            path = meta["path"]
            root = up(path)
            links = {s: href(path, where(s, lang)) for s in english}
            links["home"] = links["index"]
            here = picker(order, table, lang, {l: href(path, elsewhere(sources, english, stem, l)) for l in order})
            ctx = {"root": root, "nav": meta.get("nav", ""), "links": links, "langpicker": here,
                   "strings": Strings(table, lang)}
            alt = alternates(english, sources, stem) if any((stem, l) in sources for l in langs[1:]) else ""
            full = fill(header + body + footer, ctx)
            dest = OUT / path.strip("/") / "index.html" if path != "/" else OUT / "index.html"
            dest.parent.mkdir(parents=True, exist_ok=True)
            locales = [table[l].get("lang.locale", l) for l in order if l != lang and (stem, l) in sources]
            dest.write_text(document(meta, full, root, f"{root}assets/site.css?v={css_version}",
                                     lang=table[lang].get("lang.html", lang),
                                     locale=table[lang].get("lang.locale", lang), alt=alt,
                                     alternate_locales=locales,
                                     docs_url=f"{DOMAIN}{where('docs', lang) if 'docs' in english else '/docs/'}#install"))
            pages.append((meta, body, lang))
            if path == "/":
                # Self-contained preview for the claude.ai Artifact (no <html>/<head>; the host adds the skeleton).
                prev = ROOT / "build" / "site-preview"
                prev.mkdir(parents=True, exist_ok=True)
                pbody = fill(header + body + footer, dict(ctx, nav="home"))
                (prev / "index.html").write_text(f"<title>{meta['title']}</title>\n<meta name=\"description\" content=\"{html.escape(meta['description'])}\">\n{FONTS}\n<style>{css}</style>\n{pbody}")
            print(f"  {path:<16} → {dest.relative_to(ROOT)}")

    # The 404 is served for any unknown URL, in any language directory, so it stays English at the site root
    # with absolute links — a relative one would resolve against the URL that didn't exist.
    nf = Strings(table, "en")
    notfound = {"title": nf["notfound.page.title"], "description": nf["notfound.page.description"], "path": "/404.html"}
    nf_ctx = {"root": "/", "nav": "", "strings": nf,
              "links": {s: localized(english[s][0]["path"], "en") for s in english},
              "langpicker": picker(order, table, "en", {l: localized("/", l) for l in order})}
    nf_ctx["links"]["home"] = nf_ctx["links"]["index"]
    nf_body = fill(header + """<main id="main"><section class="page-head"><div class="wrap"><p class="eyebrow">404</p>
<h1>{{t:notfound.title}}</h1><p class="lede">{{t:notfound.lede}}</p></div></section></main>""" + footer, nf_ctx)
    (OUT / "404.html").write_text(document(notfound, nf_body, "/", f"/assets/site.css?v={css_version}", index=False))

    # lastmod comes from the newest version-bearing input for each page, so a release bump updates the pages whose
    # rendered metadata changed without dating them from generated output. Google ignores changefreq and priority.
    entries = "".join(
        f"  <url><loc>{DOMAIN}{m['path']}</loc><lastmod>{last_changed(m['source'], ROOT / 'project.yml')}</lastmod></url>\n"
        for m, _, _ in pages)
    (OUT / "sitemap.xml").write_text('<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n'
        + entries + "</urlset>\n")
    (OUT / "robots.txt").write_text(f"User-agent: *\nAllow: /\nSitemap: {DOMAIN}/sitemap.xml\n")

    # llms.txt: a short map; llms-full.txt: every page as plain text. Both English: a model reading them can
    # read English, and the localized pages say the same things.
    english_pages = [(m, b) for m, b, lang in pages if lang == "en"]
    def text_of(markup):
        markup = re.sub(r"<(script|style|svg)[\s\S]*?</\1>", "", markup)
        markup = re.sub(r"<br\s*/?>|</(p|li|h[1-6]|tr|div|pre|summary)>", "\n", markup)
        markup = re.sub(r"<[^>]+>", "", markup)
        markup = html.unescape(fill(markup, {"root": DOMAIN + "/", "nav": "", "strings": nf,
                                             "links": {s: DOMAIN + english[s][0]["path"] for s in english} | {"home": DOMAIN + "/"}}))
        return re.sub(r"\n\s*\n+", "\n\n", re.sub(r"[ \t]+", " ", markup)).strip()
    llms = [
        "# Flowlight\n",
        "> Flowlight is a free, GPL-3.0-licensed network monitor for macOS 15 or later that records observed app traffic locally."
        " It shows destinations and data volumes and can attribute network activity to AI agents, their tools, and MCP servers when evidence is available.\n",
        f"Install Flowlight {VERSION} with `brew install --cask xinbetween/tap/flowlight`.\n",
        "## Documentation\n",
    ]
    for stem, label in (
        ("docs", "Documentation and installation"),
        ("privacy", "Privacy policy"),
        ("threat-model", "Threat model"),
        ("claude-code", "Monitor Claude Code network activity"),
        ("little-snitch", "Flowlight vs. Little Snitch"),
        ("plugins", "Plugins"),
        ("releases", "Release notes"),
    ):
        llms.append(f"- [{label}]({DOMAIN}{where(stem, 'en')})")
    llms.extend([
        "\n## Optional\n",
        f"- [Download Flowlight.dmg]({DMG})",
        f"- [Source code](https://github.com/{REPO})",
        f"- [About Flowlight]({DOMAIN}{where('about', 'en')})",
        f"- [Full text for LLMs]({DOMAIN}/llms-full.txt)",
    ])
    (OUT / "llms.txt").write_text("\n".join(llms) + "\n")
    (OUT / "llms-full.txt").write_text("\n\n---\n\n".join(f"# {m['title']}\nURL: {DOMAIN}{m['path']}\n\n{text_of(b)}" for m, b in english_pages) + "\n")
    print(f"  + 404.html, sitemap.xml, robots.txt, llms.txt, llms-full.txt · version {VERSION} · "
          f"{len(pages)} pages in {len(order)} language(s)")
    print(f"  /packs/v1/official.json → {OFFICIAL_PACK_OUTPUT.relative_to(ROOT)} ({len(official_pack)} bytes)")
    print(f"  /packs/v1/provenance/ → {OFFICIAL_PACK_PROVENANCE_OUTPUT.relative_to(ROOT)} "
          f"({len(provenance_bytes)} content-addressed file(s))")
    print(f"  /advisories/v1/catalog.json → {ADVISORY_CATALOG_OUTPUT.relative_to(ROOT)} ({len(advisory_catalog)} bytes)")


class Strings(dict):
    """The strings for one language, falling back to English for anything not translated yet."""
    def __init__(self, table, lang):
        super().__init__(table["en"] | table[lang])


def elsewhere(sources, english, stem, lang):
    """Where a reader who picks a language from this page should land: the same page in that language, that
    language's home page when this one isn't translated yet, and the English page when neither exists."""
    for key in ((stem, lang), ("index", lang)):
        if key in sources:
            return sources[key][0]["path"]
    return english[stem][0]["path"]


def alternates(english, sources, stem):
    """hreflang for every language this page exists in, plus x-default pointing at the English one."""
    out = []
    for (s, lang), (meta, _, _) in sources.items():
        if s == stem:
            out.append((lang, meta["path"]))
    out.sort(key=lambda p: (p[0] != "en", p[0]))
    lines = [f'<link rel="alternate" hreflang="{lang}" href="{DOMAIN}{path}">' for lang, path in out]
    lines.append(f'<link rel="alternate" hreflang="x-default" href="{DOMAIN}{english[stem][0]["path"]}">')
    return "\n".join(lines) + "\n"


if __name__ == "__main__":
    build()
