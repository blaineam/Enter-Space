#!/usr/bin/env python3
"""Single source for the Enter Space Terms of Use and the privacy section.

Source text:   Scripts/legal/terms/<lang>.json (en is the structure; 8 translations)
               AppStore/privacy-policy-text.<locale>.txt (privacy, 9 languages)
Constants:     operator name, county, e-mail, canonical URLs are read from
               EnterSpaceShared/LegalSupport.swift (LegalConstants), the only place they live.

Outputs (all generated, never edited by hand):
  EnterSpaceShared/Legal/EnterSpaceTerms.txt   bundled in the app (English); supplementary to Apple's
                                               standard EULA, which stays the App Store license
  <site-out>/enterspace-terms.html             fragment for the website Terms page (#enterspace)
  <site-out>/enterspace-privacy.html           fragment for the website Privacy page (#enterspace)
  <site-out>/enterspace-<page>.i18n.<lang>.json  dictionary fragments, 9 languages, keys by the
                                               site's own i18n-tag key_for rule

  build-terms.py                 regenerate the repo files (and the site fragments if --site-out)
  build-terms.py --check         fail if a repo file or an existing site fragment is stale
  build-terms.py --site-out DIR  also write/check the site fragments in DIR
"""
import hashlib, html, json, os, re, sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
TERMS_DIR = os.path.join(ROOT, "Scripts", "legal", "terms")
SWIFT = os.path.join(ROOT, "EnterSpaceShared", "LegalSupport.swift")
OUT_TXT = os.path.join(ROOT, "EnterSpaceShared", "Legal", "EnterSpaceTerms.txt")
LANGS = ["en", "zh-Hans", "ja", "de", "fr", "es", "ko", "pt-BR", "it"]
POLICY_FILE = {"en": "en-US", "zh-Hans": "zh-Hans", "ja": "ja", "de": "de-DE", "fr": "fr-FR",
               "es": "es-ES", "ko": "ko", "pt-BR": "pt-BR", "it": "it"}


def constants():
    s = open(SWIFT, encoding="utf-8").read()
    out = {}
    for name, key in [("operatorName", "OPERATOR"), ("venueCounty", "COUNTY"), ("contactEmail", "EMAIL"),
                      ("termsURL", "TERMS_URL"), ("privacyURL", "PRIVACY_URL")]:
        m = re.search(r'static let %s = "([^"]+)"' % name, s)
        if not m:
            raise SystemExit(f"LegalConstants.{name} not found in LegalSupport.swift")
        out[key] = m.group(1)
    if "[" in out["COUNTY"]:
        raise SystemExit("LegalConstants.venueCounty is still a placeholder")
    return out


def key_for(value):  # same rule as the website's scripts/i18n-tag.py
    plain = html.unescape(re.sub(r"<[^>]+>", " ", value))
    words = re.findall(r"[a-z0-9]+", plain.lower())[:4]
    slug = "-".join(words)[:36] or "str"
    return slug + "." + hashlib.sha1(value.encode("utf-8")).hexdigest()[:6]


def load_terms():
    d = {}
    for lang in LANGS:
        d[lang] = json.load(open(os.path.join(TERMS_DIR, lang + ".json"), encoding="utf-8"))
    en = d["en"]
    for lang, t in d.items():
        if list(t) != list(en):
            raise SystemExit(f"{lang}.json keys differ from en.json (order and content must match)")
        for k in en:
            if sorted(re.findall(r"\{[^}]+\}", en[k])) != sorted(re.findall(r"\{[^}]+\}", t[k])) and k != "p.end":
                raise SystemExit(f"{lang}.json {k}: fields differ from English")
    return d


def numbers(en):
    n, out = 0, {}
    for k in en:
        if k.startswith("h."):
            n += 1
            out[k[2:]] = n
    return out


def fill(text, consts, nums):
    text = re.sub(r"\{sec:([a-z_]+)\}", lambda m: str(nums[m.group(1)]), text)
    for k, v in consts.items():
        text = text.replace("{" + k + "}", v)
    if re.search(r"\{[A-Za-z_:]+\}", text):
        raise SystemExit("unresolved field in: " + text[:80])
    return text


def plain_text(en, consts):
    nums = numbers(en)
    lines, first_item = [], True
    for k, v in en.items():
        v = fill(v, consts, nums)
        t = k.split(".")[0]
        if t == "title":
            lines += [v.upper()]
        elif t == "meta":
            lines += [v, ""]
        elif t == "boxh":
            lines += [v.upper()]
        elif t in ("boxli", "li"):
            lines += ["- " + v]
        elif t == "h":
            lines += ["", f"{nums[k[2:]]}. {v.upper()}", ""]
        elif t == "pb":
            lines += [v.upper(), ""]
        else:
            lines += [v, ""] if t == "p" else [v]
    text = "\n".join(lines)
    text = re.sub(r"\n{3,}", "\n\n", text)
    # a blank line after a list block, before the next paragraph/heading
    text = re.sub(r"(- [^\n]+)\n(?=[^\n-])", r"\1\n\n", text)
    return text.strip() + "\n"


def linkify(v):
    v = html.escape(v, quote=False)
    v = re.sub(r"(https://[^\s,;)]+[^\s.,;)])", r'<a href="\1">\1</a>', v)
    v = re.sub(r"\b([\w.+-]+@[\w-]+\.[\w.]+[\w])", r'<a href="mailto:\1">\1</a>', v)
    return v


def li_html(k, v):
    """Items in the dispute and general sections start with a short bold lead-in."""
    v = linkify(v)
    if k.startswith(("li.arb_", "li.gen_")):
        m = re.search(r"(?<=[^\s])(\. |。)", v)
        if m:
            cut = m.end(1) if m.group(1) == "。" else m.start(1) + 1
            v = "<strong>" + v[:cut] + "</strong>" + (" " if m.group(1) != "。" else "") + v[cut:].lstrip()
    return v


def attr(v):
    return ("data-i18n-html" if "<" in v else "data-i18n")


STYLE = """<style>
  /* Enter Space section of the Terms/Privacy pages: only what the legal pages do not already style. */
  .enterspace-section { scroll-margin-top: 96px; }
  .enterspace-section .es-summary { border: 2px solid var(--primary-color); border-radius: 12px;
    padding: var(--spacing-md) var(--spacing-lg); margin: var(--spacing-md) 0 var(--spacing-lg); }
  .enterspace-section .es-summary h2 { margin-top: 0; }
  .enterspace-section .es-warn { border-left: 4px solid var(--primary-color);
    padding: var(--spacing-xs) var(--spacing-md); font-weight: 700; }
  .enterspace-section .es-meta { color: var(--text-secondary); }
</style>"""

HOWTO = """<!-- Enter Space section for the Terms page (generated by Scripts/legal/build-terms.py in the
     Enter Space repo; do not edit by hand).
  1. Paste everything below (style + section) at the end of <div class="legal-content"> on terms/index.html.
  2. Merge enterspace-{page}.i18n.<lang>.json into i18n/{page}.<lang>.json for the nine languages
     (create the files if the page has none yet; en, zh-Hans, ja, de, fr, es, ko, pt-BR, it).
  3. If the page has no i18n script yet, add before </body>:
       <script src="/i18n/i18n.js" defer data-page="{page}"></script>
  4. The section is reachable at /{page}/#enterspace; the apps and store listings link to that URL.
-->"""


def terms_fragment(d, consts):
    en = d["en"]; nums = numbers(en)
    dict_by_lang = {l: {} for l in LANGS}
    out = [HOWTO.replace("{page}", "terms"), STYLE, '<section id="enterspace" class="enterspace-section">']
    open_list = None

    def emit(tag_open, tag_close, k, extra=""):
        v_en = fill_html(en[k], k)
        key = key_for(v_en)
        for l in LANGS:
            dict_by_lang[l][key] = fill_html(d[l][k], k)
        return f'{tag_open[:-1]}{extra} {attr(v_en)}="{key}">{v_en}{tag_close}'

    def fill_html(v, k):
        v = fill(v, consts, nums)
        return li_html(k, v)

    for k in en:
        t = k.split(".")[0]
        if t != "li" and open_list == "li":
            out.append("  </ul>"); open_list = None
        if t == "title":
            out.append("  " + emit("<h1>", "</h1>", k, ' id="enterspace-terms"'))
        elif t == "meta":
            out.append("  " + emit("<p>", "</p>", k, ' class="es-meta"'))
        elif t == "boxh":
            out.append('  <div class="es-summary">')
            out.append("    " + emit("<h2>", "</h2>", k)); out.append("    <ul>")
        elif t == "boxli":
            out.append("      " + emit("<li>", "</li>", k))
        elif t == "p" and k == "p.boxnote":
            out.append("    </ul>")
            out.append("    " + emit("<p>", "</p>", k) + "\n  </div>")
        elif t == "h":
            v_en = fill_html(en[k], k); key = key_for(v_en)
            for l in LANGS: dict_by_lang[l][key] = fill_html(d[l][k], k)
            out.append(f'  <h2 id="es-terms-{k[2:]}"><span>{nums[k[2:]]}.</span> <span {attr(v_en)}="{key}">{v_en}</span></h2>')
        elif t == "pb":
            out.append("  " + emit("<p>", "</p>", k, ' class="es-warn"'))
        elif t == "li":
            if open_list != "li":
                out.append("  <ul>"); open_list = "li"
            out.append("    " + emit("<li>", "</li>", k))
        else:
            out.append("  " + emit("<p>", "</p>", k))
    if open_list:
        out.append("  </ul>")
    out.append("</section>")
    return "\n".join(x for x in out if x != "") + "\n", dict_by_lang


def privacy_fragment(consts):
    blocks = {}
    for l in LANGS:
        raw = open(os.path.join(ROOT, "AppStore", f"privacy-policy-text.{POLICY_FILE[l]}.txt"), encoding="utf-8").read()
        blocks[l] = [b.strip() for b in raw.strip().split("\n\n")]
        if len(blocks[l]) != len(blocks["en"]):
            raise SystemExit(f"privacy text {l}: block count differs from English")
    n = len(blocks["en"])
    heading_idx = {3, 5, 7, n - 4, n - 2} if n == 15 else None
    if heading_idx is None:
        raise SystemExit("privacy text structure changed; update privacy_fragment()")
    dict_by_lang = {l: {} for l in LANGS}
    out = [HOWTO.replace("{page}", "privacy"), STYLE, '<section id="enterspace" class="enterspace-section">']
    for i in range(n):
        en_v = linkify(blocks["en"][i]); key = key_for(en_v)
        for l in LANGS: dict_by_lang[l][key] = linkify(blocks[l][i])
        if i == 0:
            out.append(f'  <h1 id="enterspace-privacy" {attr(en_v)}="{key}">{en_v}</h1>')
        elif i == 1:
            out.append(f'  <p class="es-meta" {attr(en_v)}="{key}">{en_v}</p>')
        elif i in heading_idx:
            out.append(f'  <h2 {attr(en_v)}="{key}">{en_v}</h2>')
        else:
            out.append(f'  <p {attr(en_v)}="{key}">{en_v}</p>')
    out.append("</section>")
    return "\n".join(out) + "\n", dict_by_lang


def write(path, text, check):
    old = open(path, encoding="utf-8").read() if os.path.exists(path) else None
    if check:
        return old == text
    if old != text:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        open(path, "w", encoding="utf-8").write(text)
    return True


def dump(d):
    return json.dumps(dict(sorted(d.items())), ensure_ascii=False, indent=2) + "\n"


def main():
    check = "--check" in sys.argv
    site = sys.argv[sys.argv.index("--site-out") + 1] if "--site-out" in sys.argv else None
    consts = constants(); d = load_terms()
    txt = plain_text(d["en"], consts)
    results = {OUT_TXT: write(OUT_TXT, txt, check)}
    if site:
        frag, dicts = terms_fragment(d, consts)
        results[os.path.join(site, "enterspace-terms.html")] = write(os.path.join(site, "enterspace-terms.html"), frag, check)
        for l in LANGS:
            p = os.path.join(site, f"enterspace-terms.i18n.{l}.json")
            results[p] = write(p, dump(dicts[l]), check)
        frag, dicts = privacy_fragment(consts)
        results[os.path.join(site, "enterspace-privacy.html")] = write(os.path.join(site, "enterspace-privacy.html"), frag, check)
        for l in LANGS:
            p = os.path.join(site, f"enterspace-privacy.i18n.{l}.json")
            results[p] = write(p, dump(dicts[l]), check)
    bad = [os.path.relpath(p, ROOT) if p.startswith(ROOT) else p for p, ok in results.items() if not ok]
    if check:
        if bad:
            print("FAIL: out of date, run Scripts/legal/build-terms.py:", *bad, sep="\n  ")
            return 1
        print(f"OK: Terms text{' and site fragments' if site else ''} match the source")
    else:
        print(f"wrote {len(results)} files")
    return 0


if __name__ == "__main__":
    sys.exit(main())
