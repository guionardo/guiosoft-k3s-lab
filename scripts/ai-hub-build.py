#!/usr/bin/env python3
"""Generate the static AI hub (index.html + catalog.json) from catalog.yaml."""

import argparse
import html
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_CATALOG = ROOT / "kubernetes/apps/ai/hub/catalog.yaml"
DEFAULT_OUT = ROOT / "kubernetes/apps/ai/hub/generated"


def load_yaml(path):
    """Read YAML with PyYAML when present, else Ruby's stdlib Psych (macOS)."""
    try:
        import yaml
    except ModuleNotFoundError:
        proc = subprocess.run(
            [
                "ruby",
                "-ryaml",
                "-rjson",
                "-e",
                "puts JSON.generate(YAML.safe_load(File.read(ARGV[0])))",
                str(path),
            ],
            check=False,
            capture_output=True,
            text=True,
        )
        if proc.returncode != 0:
            raise RuntimeError(
                "PyYAML is not installed and Ruby YAML fallback failed: " + proc.stderr.strip()
            )
        return json.loads(proc.stdout)
    return yaml.safe_load(path.read_text(encoding="utf-8"))


def validate_and_normalize(doc):
    if not isinstance(doc, dict):
        raise ValueError("catalog must be a mapping")
    errors = []
    if doc.get("version") != 1:
        errors.append("version must be 1")
    for field in ("title", "description"):
        if not isinstance(doc.get(field), str) or not doc[field].strip():
            errors.append(f"{field} must be a non-empty string")

    services = doc.get("services")
    if not isinstance(services, list) or not services:
        raise ValueError("\n".join(errors + ["services must be a non-empty list"]))

    normalized = []
    seen = set()
    for idx, svc in enumerate(services):
        where = f"services[{idx}]"
        if not isinstance(svc, dict):
            errors.append(f"{where} must be a mapping")
            continue

        sid = svc.get("id")
        if not isinstance(sid, str) or not re.fullmatch(r"[a-z0-9][a-z0-9-]*", sid):
            errors.append(f"{where}.id must match [a-z0-9][a-z0-9-]*")
        elif sid in seen:
            errors.append(f"{where}.id duplicates {sid!r}")
        else:
            seen.add(sid)

        for field in ("name", "summary", "hostname", "url", "protocol"):
            if not isinstance(svc.get(field), str) or not svc[field].strip():
                errors.append(f"{where}.{field} must be a non-empty string")

        hostname = svc.get("hostname")
        if isinstance(hostname, str) and not re.fullmatch(r"[a-z0-9][a-z0-9.-]*", hostname):
            errors.append(f"{where}.hostname is not a valid hostname")
        url = svc.get("url")
        if isinstance(url, str) and not re.fullmatch(r"https?://\S+", url):
            errors.append(f"{where}.url must start with http:// or https://")

        auth = svc.get("auth")
        if not isinstance(auth, dict):
            errors.append(f"{where}.auth must be a mapping")
        else:
            if not isinstance(auth.get("required"), bool):
                errors.append(f"{where}.auth.required must be a boolean")
            if not isinstance(auth.get("note"), str) or not auth["note"].strip():
                errors.append(f"{where}.auth.note must be a non-empty string")

        endpoints = svc.get("endpoints")
        norm_endpoints = []
        if not isinstance(endpoints, list) or not endpoints:
            errors.append(f"{where}.endpoints must be a non-empty list")
        else:
            for j, ep in enumerate(endpoints):
                ewhere = f"{where}.endpoints[{j}]"
                if not isinstance(ep, dict):
                    errors.append(f"{ewhere} must be a mapping")
                    continue
                for field in ("name", "url"):
                    if not isinstance(ep.get(field), str) or not ep[field].strip():
                        errors.append(f"{ewhere}.{field} must be a non-empty string")
                norm_endpoints.append(
                    {
                        "name": ep.get("name", ""),
                        "url": ep.get("url", ""),
                        "description": str(ep.get("description", "")).strip(),
                    }
                )

        examples = svc.get("examples", [])
        norm_examples = []
        if not isinstance(examples, list):
            errors.append(f"{where}.examples must be a list")
            examples = []
        for j, ex in enumerate(examples):
            ewhere = f"{where}.examples[{j}]"
            if not isinstance(ex, dict):
                errors.append(f"{ewhere} must be a mapping")
                continue
            for field in ("title", "language", "code"):
                if not isinstance(ex.get(field), str) or not ex[field].strip():
                    errors.append(f"{ewhere}.{field} must be a non-empty string")
            norm_examples.append(
                {
                    "title": ex.get("title", ""),
                    "language": ex.get("language", ""),
                    "code": ex.get("code", "").rstrip() + "\n",
                }
            )

        prompts = svc.get("prompts", [])
        norm_prompts = []
        if not isinstance(prompts, list):
            errors.append(f"{where}.prompts must be a list")
            prompts = []
        for j, prompt in enumerate(prompts):
            pwhere = f"{where}.prompts[{j}]"
            if not isinstance(prompt, dict):
                errors.append(f"{pwhere} must be a mapping")
                continue
            for field in ("title", "prompt"):
                if not isinstance(prompt.get(field), str) or not prompt[field].strip():
                    errors.append(f"{pwhere}.{field} must be a non-empty string")
            norm_prompts.append(
                {
                    "title": prompt.get("title", ""),
                    "prompt": prompt.get("prompt", "").rstrip() + "\n",
                }
            )

        dashboard = svc.get("dashboard")
        if dashboard is not None and not isinstance(dashboard, str):
            errors.append(f"{where}.dashboard must be a string or null")
        probe_job = svc.get("probe_job")
        if probe_job is not None and (not isinstance(probe_job, str) or not probe_job.strip()):
            errors.append(f"{where}.probe_job must be a non-empty string or null")

        normalized.append(
            {
                "id": sid,
                "name": svc.get("name", ""),
                "summary": svc.get("summary", "").strip(),
                "hostname": hostname,
                "url": url,
                "protocol": svc.get("protocol", "").strip(),
                "auth": {"required": auth.get("required") if isinstance(auth, dict) else None,
                         "note": auth.get("note", "").strip() if isinstance(auth, dict) else ""},
                "endpoints": norm_endpoints,
                "examples": norm_examples,
                "prompts": norm_prompts,
                "dashboard": dashboard,
                "probe_job": probe_job,
            }
        )

    if errors:
        raise ValueError("\n".join(errors))
    return {
        "version": 1,
        "title": doc["title"].strip(),
        "description": doc["description"].strip(),
        "services": normalized,
    }


def esc(value):
    return html.escape(str(value), quote=True)


def render_html(catalog):
    parts = []
    for svc in catalog["services"]:
        auth_label = "Credencial obrigatória" if svc["auth"]["required"] else "Sem credencial de aplicação"
        endpoints = "".join(
            f'<li><a href="{esc(ep["url"])}">{esc(ep["name"])}</a> '
            f'<code>{esc(ep["url"])}</code>'
            + (f' — {esc(ep["description"])}' if ep["description"] else "")
            + "</li>"
            for ep in svc["endpoints"]
        )
        examples = "".join(
            f'<h3>{esc(ex["title"])}</h3>\n'
            f'<pre><code class="language-{esc(ex["language"])}">{esc(ex["code"])}</code></pre>'
            for ex in svc["examples"]
        )
        prompt_blocks = "".join(
            f'<h4>{esc(p["title"])}</h4>\n'
            f'<pre><code class="language-text">{esc(p["prompt"])}</code></pre>'
            for p in svc.get("prompts", [])
        )
        prompts_section = (
            f"<h3>Prompts para agentes</h3>\n{prompt_blocks}" if prompt_blocks else ""
        )
        dashboard = (
            f'<p class="dashboard"><a href="{esc(svc["dashboard"])}">Dashboard</a></p>'
            if svc["dashboard"]
            else ""
        )
        parts.append(
            f"""  <section class="service" id="service-{esc(svc["id"])}">
    <div class="service-head">
      <h2>{esc(svc["name"])}</h2>
      <span class="status-badge" data-service-id="{esc(svc["id"])}">desconhecido</span>
    </div>
    <p class="summary">{esc(svc["summary"])}</p>
    <dl class="facts">
      <div><dt>URL</dt><dd><a href="{esc(svc["url"])}">{esc(svc["url"])}</a></dd></div>
      <div><dt>Hostname</dt><dd><code>{esc(svc["hostname"])}</code></dd></div>
      <div><dt>Protocolo</dt><dd>{esc(svc["protocol"])}</dd></div>
      <div><dt>Credencial</dt><dd>{esc(auth_label)} — {esc(svc["auth"]["note"])}</dd></div>
    </dl>
    <h3>Endpoints</h3>
    <ul class="endpoints">{endpoints}</ul>
    {examples}
    {prompts_section}
    {dashboard}
  </section>"""
        )

    return f"""<!doctype html>
<html lang="pt-BR">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{esc(catalog["title"])}</title>
<style>
  :root {{ color-scheme: light dark; --bg: #f7f7f4; --card: #ffffff; --ink: #1c2127; --muted: #5b6570; --line: #d9dee3; --accent: #0f6b63; --up: #16794b; --down: #a12626; --unknown: #7a5b12; }}
  @media (prefers-color-scheme: dark) {{ :root {{ --bg: #11161b; --card: #182027; --ink: #e9eef2; --muted: #9aa7b2; --line: #2c3943; --accent: #63c7bc; --up: #5fd39a; --down: #ff8b8b; --unknown: #e6c66a; }} }}
  * {{ box-sizing: border-box; }}
  body {{ margin: 0; background: var(--bg); color: var(--ink); font-family: ui-sans-serif, system-ui, -apple-system, "Segoe UI", sans-serif; line-height: 1.55; }}
  header, main, footer {{ width: min(960px, 100% - 2rem); margin-inline: auto; }}
  header {{ padding: 3rem 0 1.5rem; }}
  .kicker {{ margin: 0 0 .4rem; color: var(--accent); font-size: .8rem; font-weight: 700; letter-spacing: .12em; text-transform: uppercase; }}
  h1 {{ margin: 0 0 .6rem; font-size: clamp(1.8rem, 4vw, 2.7rem); line-height: 1.15; }}
  .description {{ max-width: 70ch; color: var(--muted); }}
  .live {{ color: var(--muted); font-size: .9rem; }}
  a {{ color: var(--accent); }}
  code {{ font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; font-size: .9em; overflow-wrap: anywhere; }}
  .service {{ background: var(--card); border: 1px solid var(--line); border-radius: 12px; padding: 1.4rem 1.5rem; margin: 0 0 1.25rem; }}
  .service-head {{ display: flex; align-items: baseline; justify-content: space-between; gap: 1rem; flex-wrap: wrap; }}
  .service h2 {{ margin: 0; font-size: 1.35rem; }}
  .service h3 {{ margin: 1.3rem 0 .4rem; font-size: .95rem; text-transform: uppercase; letter-spacing: .06em; color: var(--muted); }}
  .service h4 {{ margin: 1rem 0 .35rem; font-size: .92rem; }}
  .summary {{ margin: .6rem 0 1rem; }}
  .facts {{ display: grid; grid-template-columns: repeat(auto-fit, minmax(220px, 1fr)); gap: .7rem 1.2rem; margin: 0; }}
  .facts div {{ min-width: 0; }}
  .facts dt {{ color: var(--muted); font-size: .78rem; text-transform: uppercase; letter-spacing: .06em; }}
  .facts dd {{ margin: .1rem 0 0; }}
  .status-badge {{ border: 1px solid currentColor; border-radius: 999px; padding: .15rem .65rem; font-size: .8rem; font-weight: 600; color: var(--unknown); }}
  .status-badge[data-status="up"] {{ color: var(--up); }}
  .status-badge[data-status="down"] {{ color: var(--down); }}
  .endpoints {{ padding-left: 1.2rem; }}
  pre {{ background: color-mix(in srgb, var(--card) 70%, var(--bg)); border: 1px solid var(--line); border-radius: 8px; padding: 1rem; overflow-x: auto; }}
  footer {{ padding: 1rem 0 3rem; color: var(--muted); font-size: .85rem; }}
</style>
</head>
<body>
<header>
  <p class="kicker">Homelab · LAN-only / tailnet</p>
  <h1>{esc(catalog["title"])}</h1>
  <p class="description">{esc(catalog["description"])}</p>
  <p class="live"><span id="status-updated">status: carregando…</span> · <a href="catalog.json">catalog.json</a> · <a href="status.json">status.json</a></p>
</header>
<main>
{chr(10).join(parts)}
</main>
<footer>Gerado a partir de <code>catalog.yaml</code> no repositório; sem segredos e sem entrada de runtime.</footer>
<script>
(function () {{
  var badges = document.querySelectorAll("[data-service-id]");
  var updated = document.getElementById("status-updated");
  function setBadge(el, status) {{
    var value = (status === "up" || status === "down" || status === "unknown") ? status : "unknown";
    el.dataset.status = value;
    el.textContent = value === "up" ? "no ar" : value === "down" ? "fora do ar" : "desconhecido";
  }}
  function refresh() {{
    fetch("status.json", {{ cache: "no-store" }})
      .then(function (res) {{ if (!res.ok) throw new Error("HTTP " + res.status); return res.json(); }})
      .then(function (data) {{
        var services = data.services || {{}};
        badges.forEach(function (el) {{
          var item = services[el.dataset.serviceId];
          setBadge(el, item ? item.status : "unknown");
        }});
        if (updated) updated.textContent = "status atualizado em " + (data.generated_at || "?");
      }})
      .catch(function () {{
        badges.forEach(function (el) {{ setBadge(el, "unknown"); }});
        if (updated) updated.textContent = "status indisponível";
      }});
  }}
  refresh();
  setInterval(refresh, 60000);
}})();
</script>
</body>
</html>
"""


def build_catalog(catalog, out_dir):
    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    catalog_json = json.dumps(catalog, ensure_ascii=False, indent=2) + "\n"
    (out_dir / "catalog.json").write_text(catalog_json, encoding="utf-8")
    html = "\n".join(line.rstrip() for line in render_html(catalog).splitlines()) + "\n"
    (out_dir / "index.html").write_text(html, encoding="utf-8")
    return out_dir


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--catalog", type=Path, default=DEFAULT_CATALOG)
    parser.add_argument("--out-dir", type=Path, default=DEFAULT_OUT)
    args = parser.parse_args(argv)
    raw = load_yaml(args.catalog)
    catalog = validate_and_normalize(raw)
    out_dir = build_catalog(catalog, args.out_dir)
    print(f"built {out_dir / 'index.html'}")
    print(f"built {out_dir / 'catalog.json'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
