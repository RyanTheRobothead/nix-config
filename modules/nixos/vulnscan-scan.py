"""vulnscan-scan -- SBOMs, Grype rescans, the report and ntfy alerts.

  vulnscan-scan scan              SBOM new digests, rescan everything, alert
  vulnscan-scan summary           post the weekly summary
  vulnscan-scan notify-failure U  post that unit U failed
  vulnscan-scan nix-scan          scan the system closure with vulnxscan, alert
  vulnscan-scan nix-summary       post the weekly summary of the closure alone

Reads the inventories vulnscan-inventory writes. Image SBOMs come from the
saved archive for this host's images and from the registry, by digest, for
other hosts'. A finding is one CVE in one container, however many of its
packages carry it. A finding pages when its container is public and it is
Critical or in CISA's Known Exploited Vulnerabilities catalog. The weekly
summary lists those, then anything else new.

Trust: every CA bundle in every image (captured by Syft alongside the SBOM)
and on this host is checked against security/ca-denylist.toml, as are the
runtimes that carry their own trust decisions. New trust findings post once.
Fix watches (security/fix-watch.toml) post when a fix appears and again when
every watched container runs it.

The system closure: vulnxscan (vulnix, Grype and OSV) scans it daily. A
finding pages when it is in CISA's KEV catalog and security/nix-exclusions.toml
doesn't cover it; the weekly summary lists those and the Critical ones. The
scanners match by name and version, and on 2026-12-19 every KEV match in the
closure was false, so nothing else pages. A scanner missing from vulnxscan's
output two runs in a row alerts. A host without the image scan can run only
nix-scan (with VULNSCAN_NIX_GRYPE_UPDATE=1 to update Grype's database itself)
and nix-summary.
With VULNSCAN_FLAKE_HOST, nix-scan builds that host's system from the flake's
default branch (VULNSCAN_FLAKE) and scans it instead: how Aegis covers
SleeperService, which follows main through its nightly upgrade.

Alerts go to ntfy on SleeperService: pages and trust findings to `security`,
summaries to `digest`, unit failures and containers left a day without an
SBOM to `alerts`, urgent when known exploited.
Paths, the ntfy server and its token come from VULNSCAN_* env vars set by the
NixOS module.
"""

import base64
import csv
import hashlib
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import tomllib
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

STATE = Path(os.environ.get("VULNSCAN_STATE", "/var/lib/vulnscan"))
SPOOL = Path(os.environ.get("VULNSCAN_SPOOL", "/var/cache/vulnscan/images"))
FIXTURE = os.environ.get("VULNSCAN_KEV_FIXTURE")
TRUST_FIXTURE = os.environ.get("VULNSCAN_TRUST_FIXTURE")
# Makes Syft capture CA bundle contents alongside each SBOM
SYFT_CONFIG = os.environ.get("VULNSCAN_SYFT_CONFIG")
CA_DENYLIST = os.environ.get("VULNSCAN_CA_DENYLIST")
FIX_WATCH = os.environ.get("VULNSCAN_FIX_WATCH")
NTFY_URL = os.environ.get("VULNSCAN_NTFY_URL")
NTFY_TOKEN_FILE = os.environ.get("VULNSCAN_NTFY_TOKEN_FILE")
# Write messages to this file instead of posting them
DRY_RUN = os.environ.get("VULNSCAN_DRY_RUN")
HOST = os.environ.get("VULNSCAN_HOST", socket.gethostname())
SYSTEM = os.environ.get("VULNSCAN_SYSTEM", "/run/current-system")

INVENTORY = STATE / "inventory"
SBOMS = STATE / "sbom"
RESULTS = STATE / "results"
REPORT = STATE / "report" / "report.json"
ALERTS = STATE / "report" / "alerts.json"
METRICS = STATE / "metrics" / "vulnscan.prom"

SEVERITIES = ["Critical", "High", "Medium", "Low", "Negligible", "Unknown"]
# ntfy's message-size-limit, in bytes; longer becomes an attachment
NTFY_LIMIT = 4096
TOOL_ENV = {
    **os.environ,
    "SYFT_CHECK_FOR_APP_UPDATE": "false",
    "GRYPE_CHECK_FOR_APP_UPDATE": "false",
    # Updated once per run, explicitly, below
    "GRYPE_DB_AUTO_UPDATE": "false",
}
# Anonymous pulls of Cerberus's images from ghcr.io get throttled; Syft
# reads the registry with a read:packages token instead
GHCR_TOKEN_FILE = os.environ.get("VULNSCAN_GHCR_TOKEN_FILE")
if GHCR_TOKEN_FILE:
    TOOL_ENV |= {
        "SYFT_REGISTRY_AUTH_AUTHORITY": "ghcr.io",
        "SYFT_REGISTRY_AUTH_USERNAME": os.environ["VULNSCAN_GHCR_USER"],
        "SYFT_REGISTRY_AUTH_PASSWORD": Path(GHCR_TOKEN_FILE).read_text().strip(),
    }
# Seconds between Syft attempts when the registry throttles. ghcr.io's
# retry-after is a meaningless few microseconds, so wait our own amount
SYFT_RETRY_DELAYS = [30, 120]
# An image without an SBOM alerts once it has gone this long, then daily.
# Throttling left two of Cerberus's images unscanned for 44 hours from
# 2026-11-12 with only a journal warning; the weekly summary was next
UNSCANNED_ALERT_AFTER = 24 * 3600


def now():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def log(msg):
    print(msg, file=sys.stderr, flush=True)


def write_json(path, data):
    """Replace path atomically, so readers never see half a file."""
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(
        "w", dir=path.parent, prefix=f".{path.name}.", delete=False
    ) as f:
        json.dump(data, f, indent=2, sort_keys=True)
    os.chmod(f.name, 0o640)
    os.replace(f.name, path)


def read_json(path, default=None):
    try:
        return json.loads(path.read_text())
    except FileNotFoundError:
        return default


def containers():
    """Every container in every inventory, with its host."""
    out = []
    for inv in sorted(INVENTORY.glob("*.json")):
        data = json.loads(inv.read_text())
        for c in data["containers"]:
            out.append({**c, "host": data["host"]})
    return out


def inventory_snapshot():
    return {p.name: p.read_bytes() for p in INVENTORY.glob("*.json")}


def image_source(c):
    """Where Syft reads this container's image from, or None."""
    hexd = c["digest"].removeprefix("sha256:")
    archive = SPOOL / f"{hexd}.tar"
    if c["host"] == HOST and archive.exists():
        return f"docker-archive:{archive}"
    for ref in c["repoDigests"]:
        if ref.endswith("@" + c["digest"]):
            # lscr.io only redirects to ghcr.io, with the same digests, and
            # the token is for ghcr.io
            if ref.startswith("lscr.io/"):
                ref = "ghcr.io/" + ref.removeprefix("lscr.io/")
            return f"registry:{ref}"
    return None


def pem_fingerprints(text):
    """SHA-256 of each certificate's DER in a PEM bundle."""
    blocks = re.findall(
        r"-----BEGIN (?:TRUSTED )?CERTIFICATE-----(.*?)-----END (?:TRUSTED )?CERTIFICATE-----",
        text,
        re.S,
    )
    return sorted({hashlib.sha256(base64.b64decode("".join(b.split()))).hexdigest() for b in blocks})


def sbom_path(hexd):
    return SBOMS / f"{hexd}.cdx.json"


def cas_path(hexd):
    """The image's CA bundles: {path: [fingerprints]}."""
    return SBOMS / f"{hexd}.cas.json"


def syft(source, hexd):
    """SBOM an image, keeping only the fingerprints of its CA bundles."""
    out = sbom_path(hexd)
    tmp = out.with_name(f".{out.name}.part")
    files = out.with_name(f".{hexd}.syft.json.part")
    cmd = ["syft", source, "-o", f"cyclonedx-json={tmp}"]
    if SYFT_CONFIG:
        cmd += ["-c", SYFT_CONFIG, "-o", f"syft-json={files}"]
    # Not -q: that hides the reason when a pull fails
    for delay in [*SYFT_RETRY_DELAYS, None]:
        run = subprocess.run(cmd, capture_output=True, text=True, env=TOOL_ENV)
        if run.returncode == 0 or delay is None or "TOOMANYREQUESTS" not in run.stderr:
            break
        log(f"throttled pulling {source}; retrying in {delay}s")
        time.sleep(delay)
    if run.returncode != 0:
        tmp.unlink(missing_ok=True)
        files.unlink(missing_ok=True)
        reason = " | ".join(run.stderr.strip().splitlines()[-3:])
        raise RuntimeError(f"syft exited {run.returncode}: {reason}")
    if SYFT_CONFIG:
        bundles = {}
        for f in json.loads(files.read_text()).get("files", []):
            if f.get("contents"):
                pem = base64.b64decode(f["contents"]).decode(errors="replace")
                bundles[f["location"]["path"]] = pem_fingerprints(pem)
        files.unlink()
        write_json(cas_path(hexd), {"bundles": bundles})
    os.replace(tmp, out)


def update_sboms(cs):
    """SBOM each digest in use once, and drop SBOMs nothing uses."""
    SBOMS.mkdir(parents=True, exist_ok=True)
    wanted = {}
    for c in cs:
        wanted.setdefault(c["digest"].removeprefix("sha256:"), c)
    for hexd, c in sorted(wanted.items()):
        if sbom_path(hexd).exists() and (not SYFT_CONFIG or cas_path(hexd).exists()):
            continue
        source = image_source(c)
        if source is None:
            log(f"warning: no source for {c['host']}/{c['name']} ({c['digest']})")
            continue
        log(f"sbom {c['host']}/{c['name']} from {source}")
        try:
            syft(source, hexd)
        except RuntimeError as e:
            # One unreadable image shouldn't stop the rest being scanned
            log(f"warning: syft failed for {c['host']}/{c['name']}: {e}")
    stale = list(SBOMS.glob("*.cdx.json")) + list(SBOMS.glob("*.cas.json"))
    for f in stale + list(RESULTS.glob("*.json")):
        hexd = f.name.split(".")[0]
        if not hexd.startswith("host-") and hexd not in wanted:
            log(f"removing {f.relative_to(STATE)}")
            f.unlink()


def update_host_sbom():
    """SBOM this host's system closure when it has changed since the last.

    Scanned in a later step; generated here so it tracks every switch.
    """
    system = os.path.realpath(SYSTEM)
    marker = SBOMS / f"host-{HOST}.system"
    if marker.exists() and marker.read_text().strip() == system:
        return
    log(f"sbom {HOST} system {system}")
    out = SBOMS / f"host-{HOST}.cdx.json"
    with tempfile.TemporaryDirectory(dir=SBOMS) as tmp:
        # sbomnix also writes SPDX and CSV into its working directory
        subprocess.run(
            ["sbomnix", system, "--cdx", f"{tmp}/sbom.cdx.json"],
            check=True,
            cwd=tmp,
            stdout=subprocess.DEVNULL,
        )
        os.replace(f"{tmp}/sbom.cdx.json", out)
    marker.write_text(system + "\n")


def grype(sbom):
    out = subprocess.run(
        ["grype", "-q", f"sbom:{sbom}", "-o", "json"],
        check=True,
        capture_output=True,
        text=True,
        env=TOOL_ENV,
    ).stdout
    return json.loads(out)


def cve_id(match):
    """The CVE for a match, so a GHSA renamed to its CVE isn't 'new'."""
    vid = match["vulnerability"]["id"]
    if vid.startswith("CVE-"):
        return vid
    for related in match.get("relatedVulnerabilities", []):
        if related["id"].startswith("CVE-"):
            return related["id"]
    return vid


def known_exploited(match):
    if match["vulnerability"].get("knownExploited"):
        return True
    return any(r.get("knownExploited") for r in match.get("relatedVulnerabilities", []))


def findings_for(c, scan):
    """One finding per CVE in this container, merging the packages it hits."""
    by_id = {}
    for m in scan.get("matches", []):
        vid = cve_id(m)
        vuln = m["vulnerability"]
        f = by_id.setdefault(
            vid,
            {
                "key": f"{c['host']}/{c['name']}/{vid}",
                "host": c["host"],
                "container": c["name"],
                "exposure": c["exposure"],
                "id": vid,
                "severity": "Unknown",
                "kev": False,
                "packages": [],
                "fixedIn": [],
            },
        )
        sev = vuln.get("severity", "Unknown")
        if sev not in SEVERITIES:
            sev = "Unknown"
        if SEVERITIES.index(sev) < SEVERITIES.index(f["severity"]):
            f["severity"] = sev
        f["kev"] = f["kev"] or known_exploited(m)
        art = m["artifact"]
        pkg = f"{art['name']} {art['version']}"
        if pkg not in f["packages"]:
            f["packages"].append(pkg)
        for v in vuln.get("fix", {}).get("versions", []):
            if v not in f["fixedIn"]:
                f["fixedIn"].append(v)
    for f in by_id.values():
        # Only new findings page, so the many unfixed Criticals Debian and
        # Alpine carry page once, not every scan
        f["page"] = f["exposure"] == "public" and (f["kev"] or f["severity"] == "Critical")
    return list(by_id.values())


def self_test():
    """Fail loudly if Grype's output stops showing KEV where we look."""
    if not FIXTURE:
        return
    scan = grype(FIXTURE)
    if not any(known_exploited(m) for m in scan.get("matches", [])):
        raise SystemExit(
            "self-test: the Log4Shell fixture shows no KEV entry; "
            "Grype's JSON has changed, so KEV paging is broken"
        )


def load_toml(path):
    if not path:
        return {}
    with open(path, "rb") as f:
        return tomllib.load(f)


def version_key(v):
    """Digits in order: go1.27.2 -> (1, 27, 2); 8.5.11-r1 -> (8, 5, 11, 1)."""
    return tuple(int(x) for x in re.findall(r"\d+", v.removeprefix("go")))


def runtime_fix(version, rt):
    """(passes, the fix on its line or None) under the denylist's line rule."""
    v = version_key(version)
    line = rt["line"]
    fixes = sorted(version_key(f) for f in rt["fixed"])
    same = [f for f in fixes if f[:line] == v[:line]]
    if same:
        return v >= same[0], ".".join(map(str, same[0]))
    return v[:line] > max(f[:line] for f in fixes), None


def components(sbom):
    """(purl without version, version) for every component in a CycloneDX SBOM."""
    out = []
    for comp in read_json(sbom, {}).get("components", []):
        purl = comp.get("purl", "")
        if "@" in purl and comp.get("version"):
            out.append((purl.split("@")[0], comp["version"]))
    return out


def host_bundles():
    """This host's CA bundles: the system one and any certifi in the closure.

    nixpkgs' certifi uses NIX_SSL_CERT_FILE over its own cacert.pem when set;
    this unit gets the same environment as other services, so follow suit.
    """
    paths = ["/etc/ssl/certs/ca-certificates.crt"]
    if os.environ.get("NIX_SSL_CERT_FILE"):
        return {p: pem_fingerprints(Path(p).read_text()) for p in {paths[0], os.environ["NIX_SSL_CERT_FILE"]}}
    closure = subprocess.run(
        ["nix-store", "-qR", os.path.realpath(SYSTEM)],
        check=True,
        capture_output=True,
        text=True,
    ).stdout.split()
    for store_path in closure:
        if "certifi" in store_path:
            paths += [str(p) for p in Path(store_path).glob("lib/*/site-packages/certifi/cacert.pem")]
    return {p: pem_fingerprints(Path(p).read_text()) for p in paths if os.path.exists(p)}


def trust_findings(denylist, where, exposure, bundles, comps):
    """One finding per distrusted certificate or unfixed runtime in one place."""
    out = []
    for cert in denylist.get("certificate", []):
        paths = sorted(p for p, fps in bundles.items() if cert["sha256"] in fps)
        if paths:
            out.append(
                {
                    "key": f"{where}/trust/{cert['name']}",
                    "where": where,
                    "exposure": exposure,
                    "kind": "certificate",
                    "name": cert["name"],
                    "paths": paths,
                    "why": cert["why"],
                }
            )
    for rt in denylist.get("runtime", []):
        bad = []
        for purl, version in comps:
            if purl in rt["purls"]:
                ok, fix = runtime_fix(version, rt)
                if not ok and version not in [b[0] for b in bad]:
                    bad.append((version, fix))
        if bad:
            out.append(
                {
                    "key": f"{where}/trust/{rt['name']}",
                    "where": where,
                    "exposure": exposure,
                    "kind": "runtime",
                    "name": rt["name"],
                    "versions": [{"version": v, "fixedIn": f} for v, f in bad],
                    "why": rt["why"],
                }
            )
    return out


def check_trust(cs):
    """Trust findings for every container and this host, and what went unchecked."""
    denylist = load_toml(CA_DENYLIST)
    if not denylist:
        return [], []
    found, unchecked = [], []
    for c in cs:
        where = f"{c['host']}/{c['name']}"
        hexd = c["digest"].removeprefix("sha256:")
        cas = read_json(cas_path(hexd))
        if cas is None or not sbom_path(hexd).exists():
            # Not checked is not clean
            unchecked.append(where)
            continue
        found += trust_findings(
            denylist, where, c["exposure"], cas["bundles"], components(sbom_path(hexd))
        )
    host_sbom = SBOMS / f"host-{HOST}.cdx.json"
    found += trust_findings(
        denylist, f"{HOST}/(system)", "host", host_bundles(), components(host_sbom)
    )
    return found, unchecked


def check_watches(cs, scans):
    """Each fix watch's state in every container it names.

    Grype matches only vulnerable versions, so while it matches a watched CVE
    in a container, that container waits; once it matches the CVE somewhere
    in the watch but not here, this one is fixed. Only when Grype matches it
    nowhere (fixed everywhere, or not in its data yet) does the upstream
    `fixed` release decide, compared by its numbers. Distro versions are
    never compared here: digits alone order 1.1.0-2build2 above
    1.1.0-2ubuntu0.1, which dpkg doesn't.
    """
    out = []
    for w in load_toml(FIX_WATCH).get("watch", []):
        status = {"name": w["name"], "then": w["then"], "containers": []}
        checked = []
        for where in w["containers"]:
            host, name = where.split("/", 1)
            c = next((c for c in cs if c["host"] == host and c["name"] == name), None)
            entry = {"where": where, "state": "unchecked", "versions": []}
            status["containers"].append(entry)
            if c is None:
                continue
            hexd = c["digest"].removeprefix("sha256:")
            if not sbom_path(hexd).exists():
                continue
            comps = components(sbom_path(hexd))
            entry["versions"] = sorted({v for p, v in comps if p in w["purls"]})
            matches = [
                m for m in scans.get(hexd, {}).get("matches", []) if cve_id(m) in w["cves"]
            ]
            learned = sorted(
                {fv for m in matches for fv in m["vulnerability"].get("fix", {}).get("versions", [])}
            )
            entry["learned"] = bool(learned)
            entry["threshold"] = ", ".join(learned) or w.get("fixed", "a fixed release")
            checked.append((entry, bool(matches)))
        known = any(matched for _, matched in checked)
        for entry, matched in checked:
            if matched:
                entry["state"] = "waiting"
            elif known or "fixed" not in w:
                entry["state"] = "fixed"
            else:
                # No such package any more counts as fixed
                ok = all(version_key(v) >= version_key(w["fixed"]) for v in entry["versions"])
                entry["state"] = "fixed" if ok else "waiting"
        states = [e["state"] for e in status["containers"]]
        status["done"] = all(s == "fixed" for s in states)
        status["fixKnown"] = any(e.get("learned") for e in status["containers"])
        out.append(status)
    return out


def trust_self_test():
    """Fail loudly if a planted emSign G3 certificate isn't caught."""
    if not TRUST_FIXTURE:
        return
    bundles = {TRUST_FIXTURE: pem_fingerprints(Path(TRUST_FIXTURE).read_text())}
    hits = trust_findings(load_toml(CA_DENYLIST), "self-test", "local", bundles, [])
    if not any(h["name"] == "emSign ECC Root CA - G3" for h in hits):
        raise SystemExit("self-test: the planted emSign G3 certificate wasn't flagged")


def describe_trust(group):
    """One line per place: everything it trusts that it shouldn't."""
    where = group[0]["where"]
    bits = []
    certs = [t for t in group if t["kind"] == "certificate"]
    if certs:
        paths = sorted({p for t in certs for p in t["paths"]})
        shown = ", ".join(paths[:2]) + (f" +{len(paths) - 2}" if len(paths) > 2 else "")
        bits.append(f"trusts {', '.join(t['name'] for t in certs)} ({shown})")
    for t in group:
        if t["kind"] == "runtime":
            for v in t["versions"]:
                fix = (
                    f"fixed in {v['fixedIn']}"
                    if v["fixedIn"]
                    else "no fix on this release line"
                )
                bits.append(f"{t['name']} {v['version'].removeprefix('go')}: {fix}")
    return f"{where}: " + "; ".join(bits)


def trust_lines(trust):
    groups = {}
    for t in trust:
        groups.setdefault(t["where"], []).append(t)
    # Public services first
    order = {"public": 0, "host": 1, "tailnet": 2, "local": 3}
    return [
        describe_trust(g)
        for _, g in sorted(groups.items(), key=lambda kv: (order.get(kv[1][0]["exposure"], 9), kv[0]))
    ]


def describe_watch(w):
    parts = []
    for e in w["containers"]:
        versions = ", ".join(e["versions"]) or "not present"
        if e["state"] == "unchecked":
            parts.append(f"{e['where']} not checked")
        elif e["state"] == "fixed":
            parts.append(f"{e['where']} {versions}, fixed")
        else:
            parts.append(f"{e['where']} {versions} (needs {e['threshold']})")
    return f"{w['name']}: " + "; ".join(parts)


def rank(f):
    # Pages first, then by severity, with what can be patched now leading
    return (
        not f["page"],
        SEVERITIES.index(f["severity"]),
        not f["kev"],
        not f["fixedIn"],
        f["key"],
    )


def describe(f):
    pkgs = ", ".join(f["packages"][:2])
    if len(f["packages"]) > 2:
        pkgs += f" +{len(f['packages']) - 2}"
    kev = ", known exploited" if f["kev"] else ""
    if f["fixedIn"]:
        fix = "fixed in " + ", ".join(f["fixedIn"][:2])
    else:
        fix = "no fix yet: mitigate"
    return f"{f['host']}/{f['container']}: {f['id']} {f['severity']}{kev} in {pkgs}; {fix}"


def message(title, lines, footer="", report=None):
    """An ntfy message that fits, ending with how many lines didn't.

    The title's first line is the notification's title; any further lines
    open the body.
    """
    first, _, rest = title.partition("\n")
    out = [rest] if rest else []
    for i, line in enumerate(lines):
        more = f"...and {len(lines) - i} more in {report or REPORT}"
        if len("\n".join(out + ["- " + line, more, footer]).encode()) > NTFY_LIMIT:
            out.append(more)
            break
        out.append("- " + line)
    if footer:
        out.append(footer)
    return {"title": first.replace("**", ""), "body": "\n".join(out) or first.replace("**", "")}


def post(msg, topic, priority=3, tags=()):
    """Publish to ntfy. Priority 5 (urgent) breaks through Do Not Disturb."""
    payload = {
        "topic": topic,
        "title": msg["title"],
        "message": msg["body"],
        "priority": priority,
        "tags": list(tags),
        "markdown": True,
    }
    if DRY_RUN:
        with open(DRY_RUN, "a") as f:
            f.write(json.dumps(payload) + "\n")
        return
    if not NTFY_URL or not NTFY_TOKEN_FILE or not os.path.exists(NTFY_TOKEN_FILE):
        log("no ntfy server configured; message follows")
        log(json.dumps(payload))
        return
    token = Path(NTFY_TOKEN_FILE).read_text().strip()
    req = urllib.request.Request(
        NTFY_URL,
        data=json.dumps(payload).encode(),
        headers={
            "Content-Type": "application/json",
            "Authorization": f"Bearer {token}",
            "User-Agent": "vulnscan",
        },
    )
    urllib.request.urlopen(req, timeout=30).close()


def write_metrics(report):
    lines = [
        "# HELP vulnscan_findings Open findings, one per container and CVE",
        "# TYPE vulnscan_findings gauge",
    ]
    counts = {}
    for f in report["findings"]:
        k = (f["host"], f["exposure"], f["severity"])
        counts[k] = counts.get(k, 0) + 1
    for (host, exposure, sev), n in sorted(counts.items()):
        lines.append(
            f'vulnscan_findings{{host="{host}",exposure="{exposure}",severity="{sev}"}} {n}'
        )
    lines += [
        "# HELP vulnscan_trust_findings Places trusting a distrusted root or running an unfixed runtime",
        "# TYPE vulnscan_trust_findings gauge",
        f"vulnscan_trust_findings {len({t['where'] for t in report['trust']})}",
        "# HELP vulnscan_fix_watch_waiting Fix watches still waiting for a fixed image",
        "# TYPE vulnscan_fix_watch_waiting gauge",
        f"vulnscan_fix_watch_waiting {sum(not w['done'] for w in report['watches'])}",
        "# HELP vulnscan_unscanned_containers Containers whose image has no SBOM, so no findings",
        "# TYPE vulnscan_unscanned_containers gauge",
        f"vulnscan_unscanned_containers {len(report['unscanned'])}",
        "# HELP vulnscan_last_scan_timestamp_seconds When the last scan finished",
        "# TYPE vulnscan_last_scan_timestamp_seconds gauge",
        f"vulnscan_last_scan_timestamp_seconds {int(time.time())}",
    ]
    METRICS.parent.mkdir(parents=True, exist_ok=True)
    tmp = METRICS.with_name(f".{METRICS.name}.part")
    tmp.write_text("\n".join(lines) + "\n")
    os.chmod(tmp, 0o640)
    os.replace(tmp, METRICS)


def page_level(f):
    return "kev" if f["kev"] else "critical"


def pages(state, findings):
    """What to page, and record it: findings that start paging, and ones
    that page already but have since become known exploited.

    state["paged"] holds the level each key last paged at. A finding seen
    before it qualified (not yet in KEV, or a severity Grype raised later)
    still pages when it does; one that resolves can page again if it returns.
    """
    if "paged" not in state:
        # Before this existed, pages went only to unseen keys. The Critical
        # baseline was deliberately not paged when the threshold widened on
        # 2026-11-02; known-exploited findings were never paged at all
        state["paged"] = {
            f["key"]: "critical" for f in findings if f["page"] and not f["kev"]
        }
    paged = state["paged"]
    new, escalated = [], []
    for f in findings:
        if not f["page"]:
            continue
        level = page_level(f)
        if f["key"] not in paged:
            new.append(f)
        elif level == "kev" and paged[f["key"]] != "kev":
            escalated.append(f)
        paged[f["key"]] = level
    current = {f["key"] for f in findings if f["page"]}
    for key in set(paged) - current:
        del paged[key]
    return new, escalated


def scan():
    cs = containers()
    update_sboms(cs)
    update_host_sbom()
    subprocess.run(["grype", "-q", "db", "update"], check=True, env=TOOL_ENV)
    self_test()
    trust_self_test()

    RESULTS.mkdir(parents=True, exist_ok=True)
    scans = {}
    findings = []
    for c in cs:
        hexd = c["digest"].removeprefix("sha256:")
        sbom = SBOMS / f"{hexd}.cdx.json"
        if not sbom.exists():
            continue
        if hexd not in scans:
            scans[hexd] = grype(sbom)
            write_json(RESULTS / f"{hexd}.json", scans[hexd])
        findings += findings_for(c, scans[hexd])
    findings.sort(key=rank)
    unscanned = sorted(
        f"{c['host']}/{c['name']}"
        for c in cs
        if not (SBOMS / f"{c['digest'].removeprefix('sha256:')}.cdx.json").exists()
    )

    trust, unchecked = check_trust(cs)
    watches = check_watches(cs, scans)

    report = {
        "generated": now(),
        "unscanned": unscanned,
        "findings": findings,
        "trust": trust,
        "trustUnchecked": unchecked,
        "watches": watches,
    }
    write_json(REPORT, report)
    write_metrics(report)

    state = read_json(ALERTS)
    current = {f["key"]: f for f in findings}
    if state is None:
        # First run: one message for what's already there, not a flood
        state = {"seen": {}, "resolved": {}, "lastSummary": now(), "paged": {}}
        for f in findings:
            if f["page"]:
                state["paged"][f["key"]] = page_level(f)
        paging = [f for f in findings if f["page"]]
        if paging:
            title = (
                f"**Vulnerability scanning is live.** {len(paging)} findings on "
                f"public services are Critical or known exploited:"
            )
        else:
            title = (
                "**Vulnerability scanning is live.** Nothing on public services "
                "is Critical or known exploited."
            )
        post(message(title, [describe(f) for f in paging]), "security")
    else:
        new, escalated = pages(state, findings)
        if new:
            post(
                message(
                    f"**{len(new)} new vulnerabilities on public services**",
                    [describe(f) for f in new],
                ),
                "security",
                5 if any(f["kev"] for f in new) else 4,
                ["rotating_light"],
            )
        if escalated:
            post(
                message(
                    f"**{len(escalated)} vulnerabilities on public services are now known exploited**",
                    [describe(f) for f in escalated],
                ),
                "security",
                5,
                ["rotating_light"],
            )
    alert_trust(state, trust)
    alert_watches(state, watches)
    alert_unscanned(state, unscanned)
    for key in set(state["seen"]) - set(current):
        state["resolved"][key] = now()
        del state["seen"][key]
    for key in current:
        state["seen"].setdefault(key, now())
        state["resolved"].pop(key, None)
    write_json(ALERTS, state)
    log(f"{len(findings)} findings, {sum(f['page'] for f in findings)} paging")


def alert_trust(state, trust):
    seen = state.get("trustSeen")
    if seen is None:
        # First trust check: one message for what's already there
        seen = {}
        if trust:
            title = (
                f"**Trust-store check is live.** {len({t['where'] for t in trust})} "
                "places trust distrusted roots or run a runtime without the fix:"
            )
        else:
            title = "**Trust-store check is live.** Nothing trusts a distrusted root."
        post(message(title, trust_lines(trust)), "security")
    else:
        new = [t for t in trust if t["key"] not in seen]
        if new:
            post(message(f"**{len(new)} new trust findings**", trust_lines(new)), "security", 4, ["lock"])
    state["trustSeen"] = {t["key"]: seen.get(t["key"], now()) for t in trust}


def alert_watches(state, watches):
    prev = state.setdefault("watches", {})
    for w in watches:
        was = prev.get(w["name"], {})
        if w["done"] and not was.get("done"):
            post(
                message(
                    f"**{w['name']} is fixed** in every watched container. Now: {w['then']}",
                    [describe_watch(w)],
                ),
                "security",
                3,
                ["white_check_mark"],
            )
        elif w["fixKnown"] and not was.get("fixKnown"):
            post(
                message(
                    f"**{w['name']}: a fix exists.** Waiting for the images to update.",
                    [describe_watch(w)],
                ),
                "security",
            )
        prev[w["name"]] = {"done": w["done"], "fixKnown": w["fixKnown"]}
    # A watch removed from fix-watch.toml takes its state with it
    for name in set(prev) - {w["name"] for w in watches}:
        del prev[name]


def alert_unscanned(state, unscanned):
    """Alert on containers that have gone a day without an SBOM, then daily
    while they stay that way.

    state["unscanned"] holds when each was first seen unscanned and when it
    last alerted. One that gets scanned drops out, so it starts over if it
    is ever unscanned again.
    """
    prev = state.get("unscanned", {})
    cur = {name: prev.get(name, {"since": now()}) for name in unscanned}
    t = time.time()

    def overdue(stamp):
        return t - datetime.fromisoformat(stamp).timestamp() >= UNSCANNED_ALERT_AFTER

    due = sorted(
        name
        for name, u in cur.items()
        if overdue(u["since"]) and overdue(u.get("alerted", u["since"]))
    )
    if due:
        post(
            message(
                f"**{len(due)} containers unscanned for over a day**\n"
                "No SBOM, so their vulnerabilities aren't being checked.",
                [f"{name}, since {cur[name]['since']}" for name in due],
                "Syft's errors are in `journalctl -u vulnscan-scan`.",
            ),
            "alerts",
            4,
            ["warning"],
        )
        for name in due:
            cur[name]["alerted"] = now()
    state["unscanned"] = cur


def summary():
    report = read_json(REPORT)
    state = read_json(ALERTS)
    if report is None or state is None:
        raise SystemExit("no report yet; has vulnscan-scan run?")
    since = state["lastSummary"]
    findings = report["findings"]
    totals = []
    for host in sorted({f["host"] for f in findings}):
        counts = [
            f"{sum(f['host'] == host and f['severity'] == s for f in findings)} {s}"
            for s in SEVERITIES[:3]
        ]
        totals.append(f"{host}: " + ", ".join(counts))
    new = [f for f in findings if state["seen"].get(f["key"], "") > since]
    resolved = [k for k, t in state["resolved"].items() if t > since]
    paging = [f for f in findings if f["page"]]
    kev = [f for f in paging if f["kev"]]
    footer_bits = [f"{len(resolved)} resolved since the last summary"]
    if report["unscanned"]:
        footer_bits.append("not scanned: " + ", ".join(report["unscanned"]))
    trust = report.get("trust", [])
    unchecked = report.get("trustUnchecked", [])
    waiting = [w for w in report.get("watches", []) if not w["done"]]
    title = (
        f"**Weekly vulnerability summary** ({'; '.join(totals) or 'no findings'})\n"
        f"On public services: {len(kev)} known exploited, {len(paging) - len(kev)} other Critical. "
        f"{len(new)} new since the last summary. "
        f"Trust: {len({t['where'] for t in trust})} places flagged, {len(unchecked)} unchecked; "
        f"{len(waiting)} fix watches waiting"
    )
    lines = [describe(f) for f in paging] + [describe(f) for f in new if not f["page"]]
    post(message(title, lines, "; ".join(footer_bits)), "digest")
    # The system closure's own message, so neither list pushes the other off
    nix_title, nix_lines = nix_summary_lines()
    if nix_title:
        post(message(nix_title, nix_lines, report=NIX / "report.json"), "digest")
    # Its own message, so the Critical list can't push it off the end
    if trust or unchecked or waiting:
        detail = [describe_watch(w) for w in waiting] + trust_lines(trust)
        if unchecked:
            detail.append("trust not checked: " + ", ".join(unchecked))
        post(message("**Trust and fix watches**", detail), "digest", 2)
    state["lastSummary"] = now()
    state["resolved"] = {}
    write_json(ALERTS, state)


NIX = STATE / "nix"
NIX_DAYS = 45
NIX_EXCLUSIONS = os.environ.get("VULNSCAN_NIX_EXCLUSIONS")
NIX_METRICS = STATE / "metrics" / "vulnscan-nix.prom"
KEV_URL = os.environ.get(
    "VULNSCAN_KEV_URL",
    "https://www.cisa.gov/sites/default/files/feeds/known_exploited_vulnerabilities.json",
)
# Replay a vulnxscan CSV instead of scanning (tests and dry runs)
NIX_CSV = os.environ.get("VULNSCAN_NIX_CSV")
# OSV's rows carry OSV-* IDs, never CVEs, so they can't match KEV; OSV adds
# to the summary's counts only
NIX_SCANNERS = ["vulnix", "grype", "osv"]
# Update Grype's database before the closure scan: set on hosts without the
# image scan, which otherwise keeps it current. A dry run with it set updates
# whichever cache GRYPE_DB_CACHE_DIR names, so give a dry run its own.
NIX_GRYPE_UPDATE = os.environ.get("VULNSCAN_NIX_GRYPE_UPDATE") == "1"
# Scan another host's system as the flake's default branch builds it, not
# this host's /run/current-system
FLAKE = os.environ.get("VULNSCAN_FLAKE")
FLAKE_HOST = os.environ.get("VULNSCAN_FLAKE_HOST")
# vulnxscan carries on without a scanner that fails (vulnix, when NVD is
# slow): alert once one has been missing this many runs, then daily
NIX_MISSING_ALERT_RUNS = 2


def kev_catalog():
    """CISA's known-exploited CVE IDs. vulnxscan's rows carry no KEV flag,
    so a failed fetch fails the run: paging on KEV can't silently stop."""
    for attempt in (1, 2):
        try:
            req = urllib.request.Request(KEV_URL, headers={"User-Agent": "vulnscan"})
            with urllib.request.urlopen(req, timeout=60) as r:
                data = json.load(r)
            break
        except OSError as e:
            if attempt == 2:
                raise SystemExit(f"can't fetch CISA's KEV catalog: {e}")
            time.sleep(30)
    ids = {v["cveID"] for v in data["vulnerabilities"]}
    # The same kind of check as the image scan's Log4Shell fixture
    if "CVE-2021-44228" not in ids:
        raise SystemExit("CISA's KEV catalog has no Log4Shell entry; its format has changed")
    return ids


def update_grype_db():
    """Update Grype's database for the closure scan. If the update fails
    twice but a database is already there, scan with it: Grype itself fails
    the scan (and so the unit) once it is older than its 5-day limit."""
    for attempt in (1, 2):
        run = subprocess.run(["grype", "db", "update"], capture_output=True, text=True, env=TOOL_ENV)
        if run.returncode == 0:
            return
        reason = (run.stderr or run.stdout).strip().splitlines()[-1:] or ["no output"]
        log(f"grype db update failed ({run.returncode}): {reason[0]}")
        if attempt == 1:
            time.sleep(30)
    status = subprocess.run(["grype", "db", "status"], capture_output=True, env=TOOL_ENV)
    if status.returncode != 0:
        raise SystemExit("can't update Grype's database, and there is none to scan with")
    log("scanning with the database already there")


def flake_system():
    """Build FLAKE_HOST's system at the flake's current revision, with an
    out-link in this state that keeps it (and its .drv files, which sbomnix
    reads) from garbage collection. Returns its store path and revision."""
    for attempt in range(2):
        meta = subprocess.run(
            ["nix", "flake", "metadata", "--json", "--refresh", FLAKE],
            capture_output=True,
            text=True,
        )
        if meta.returncode == 0:
            break
        if attempt == 0:
            # A GitHub blip shouldn't fail the night's scan
            log(f"can't resolve {FLAKE}, retrying in 60 s")
            time.sleep(60)
    else:
        tail = "\n".join(meta.stderr.strip().splitlines()[-5:])
        raise SystemExit(f"can't resolve {FLAKE}:\n{tail}")
    info = json.loads(meta.stdout)
    # The locked URL pins this exact revision for the build
    attr = f"{info['url']}#nixosConfigurations.{FLAKE_HOST}.config.system.build.toplevel"
    link = STATE / "system"
    build = subprocess.run(
        ["nix", "build", "--out-link", str(link), attr],
        capture_output=True,
        text=True,
    )
    if build.returncode != 0:
        tail = "\n".join(build.stderr.strip().splitlines()[-5:])
        raise SystemExit(f"can't build {FLAKE_HOST}'s system at {info['revision']}:\n{tail}")
    return os.path.realpath(link), info["revision"]


def nix_exclusions():
    """security/nix-exclusions.toml: findings known to be false. An entry
    with neither `versions` nor `fixed` covers any version (not this
    package at all); `versions` covers exactly those, `fixed` that version
    and later, so an affected copy elsewhere in the closure still shows.
    A malformed entry fails the run rather than covering more than meant."""
    entries = load_toml(NIX_EXCLUSIONS).get("exclude", []) if NIX_EXCLUSIONS else []
    for e in entries:
        missing = {"id", "package", "reason"} - set(e)
        unknown = set(e) - {"id", "package", "reason", "versions", "fixed"}
        if missing or unknown:
            raise SystemExit(
                f"nix exclusion {e}: missing {sorted(missing)}, unknown {sorted(unknown)}"
            )
        if "versions" in e and not (
            isinstance(e["versions"], list) and all(isinstance(v, str) for v in e["versions"])
        ):
            raise SystemExit(f"nix exclusion {e}: versions must be a list of strings")
        if "fixed" in e and not (isinstance(e["fixed"], str) and version_key(e["fixed"])):
            raise SystemExit(f"nix exclusion {e}: fixed must be a version string")
        if "versions" in e and "fixed" in e:
            raise SystemExit(f"nix exclusion {e}: give versions or fixed, not both")
    return entries


def excluded(entries, vid, package, version):
    for e in entries:
        if e["id"] != vid or e["package"] != package:
            continue
        if "versions" in e:
            if version in e["versions"]:
                return True
        elif "fixed" in e:
            if version_key(version) >= version_key(e["fixed"]):
                return True
        else:
            return True
    return False


def cvss_severity(score):
    try:
        score = float(score)
    except (TypeError, ValueError):
        return "Unknown"
    for floor, name in ((9, "Critical"), (7, "High"), (4, "Medium"), (0.1, "Low")):
        if score >= floor:
            return name
    return "Unknown"


def vulnxscan(system, out):
    """Run vulnxscan (vulnix, Grype and OSV) on the closure; its CSV rows."""
    if NIX_CSV:
        shutil.copyfile(NIX_CSV, out / "vulnxscan.csv")
    else:
        with tempfile.TemporaryDirectory(dir=out) as tmp:
            # Grype reads the database the scan unit keeps current
            run = subprocess.run(
                ["vulnxscan", system, "--out", f"{tmp}/vulns.csv"],
                capture_output=True,
                text=True,
                cwd=tmp,
                env=TOOL_ENV,
            )
            # Whole: a dropped scanner's warning comes early, before the
            # findings table vulnxscan logs at the end
            (out / "vulnxscan.log").write_text(run.stderr)
            if run.returncode != 0:
                raise SystemExit(f"vulnxscan failed ({run.returncode}); see {out}/vulnxscan.log")
            if not os.path.exists(f"{tmp}/vulns.csv"):
                raise SystemExit(f"vulnxscan found nothing at all, which no run so far has; see {out}/vulnxscan.log")
            os.replace(f"{tmp}/vulns.csv", out / "vulnxscan.csv")
    with open(out / "vulnxscan.csv", newline="") as f:
        reader = csv.DictReader(f)
        rows = list(reader)
    # vulnxscan drops vulnix's column when vulnix fails, but always writes
    # Grype's and OSV's (a hard failure of either fails vulnxscan, so this
    # unit). Count a scanner only if it found something: every trial day had
    # hundreds from vulnix and Grype and about 40 from OSV, so none means it
    # didn't really run (no SBOM matches, an empty answer from osv.dev).
    scanners = [k for k in NIX_SCANNERS if any(r.get(k) == "1" for r in rows)]
    return rows, scanners


def nix_findings(rows, scanners, kev, exclusions):
    """One finding per CVE and package, however many versions carry it, so
    a version bump that doesn't fix it isn't new."""
    found = {}
    for r in rows:
        key = f"{r['vuln_id']} {r['package']}"
        f = found.setdefault(
            key,
            {
                "key": key,
                "id": r["vuln_id"],
                "package": r["package"],
                "versions": [],
                "score": None,
                "scanners": [],
                "kev": r["vuln_id"] in kev,
                "excludedVersions": [],
            },
        )
        version = r.get("version_local", "")
        f["versions"].append(version)
        try:
            score = float(r.get("severity") or "")
            f["score"] = max(score, f["score"] or 0)
        except ValueError:
            pass
        for k in scanners:
            if r.get(k) == "1" and k not in f["scanners"]:
                f["scanners"].append(k)
        if excluded(exclusions, r["vuln_id"], r["package"], version):
            f["excludedVersions"].append(version)
    for f in found.values():
        f["severity"] = cvss_severity(f["score"])
        f["excluded"] = len(f["excludedVersions"]) == len(f["versions"])
    return sorted(
        found.values(),
        key=lambda f: (f["excluded"], not f["kev"], -(f["score"] or 0), f["key"]),
    )


def describe_nix(f):
    kev = ", known exploited" if f["kev"] else ""
    versions = ", ".join(sorted(set(f["versions"]) - set(f["excludedVersions"])))
    return f"{HOST} system: {f['id']} {f['severity']}{kev} in {f['package']} {versions} ({'+'.join(f['scanners'])})"


def write_nix_metrics(report):
    counts = {}
    for f in report["findings"]:
        k = (f["severity"], str(f["excluded"]).lower())
        counts[k] = counts.get(k, 0) + 1
    lines = [
        "# HELP vulnscan_nix_findings Findings in the system closure, one per CVE and package",
        "# TYPE vulnscan_nix_findings gauge",
    ]
    for (sev, exc), n in sorted(counts.items()):
        lines.append(f'vulnscan_nix_findings{{host="{HOST}",severity="{sev}",excluded="{exc}"}} {n}')
    lines += [
        "# HELP vulnscan_nix_kev Known-exploited findings in the system closure, not excluded",
        "# TYPE vulnscan_nix_kev gauge",
        f'vulnscan_nix_kev{{host="{HOST}"}} {sum(f["kev"] and not f["excluded"] for f in report["findings"])}',
        "# HELP vulnscan_nix_scanners_missing Scanners missing from the last closure scan",
        "# TYPE vulnscan_nix_scanners_missing gauge",
        f'vulnscan_nix_scanners_missing{{host="{HOST}"}} {len(report["missing"])}',
        "# HELP vulnscan_nix_last_scan_timestamp_seconds When the last closure scan finished",
        "# TYPE vulnscan_nix_last_scan_timestamp_seconds gauge",
        f'vulnscan_nix_last_scan_timestamp_seconds{{host="{HOST}"}} {int(time.time())}',
    ]
    NIX_METRICS.parent.mkdir(parents=True, exist_ok=True)
    tmp = NIX_METRICS.with_name(f".{NIX_METRICS.name}.part")
    tmp.write_text("\n".join(lines) + "\n")
    os.chmod(tmp, 0o640)
    os.replace(tmp, NIX_METRICS)


def alert_nix_missing(state, missing):
    """Alert once a scanner has been missing NIX_MISSING_ALERT_RUNS runs in
    a row, then daily while it stays missing; a full run starts over."""
    if not missing:
        state.pop("missing", None)
        return
    m = state.get("missing", {"since": now(), "runs": 0})
    m["runs"] += 1
    m["scanners"] = missing
    last = m.get("alerted")
    if m["runs"] >= NIX_MISSING_ALERT_RUNS and (
        # Runs are daily but finish at varying times (NVD is slow exactly
        # when vulnix drops out), so not a full day
        last is None or time.time() - datetime.fromisoformat(last).timestamp() >= 20 * 3600
    ):
        post(
            message(
                f"**{HOST}'s system scan is missing {', '.join(missing)}**\n"
                f"{m['runs']} runs in a row since {m['since']}, so its findings aren't checked.",
                [],
                f"Why: {NIX}/<date>/vulnxscan.log.",
            ),
            "alerts",
            4,
            ["warning"],
        )
        m["alerted"] = now()
    state["missing"] = m


def nix_scan():
    """Scan the system closure with vulnxscan, page on new known-exploited
    findings that no exclusion covers, and record the rest for the summary."""
    real = Path("/var/lib/vulnscan")
    if (DRY_RUN or NIX_CSV) and (STATE == real or real in STATE.parents):
        # Its state would become a real run's: set VULNSCAN_STATE elsewhere
        raise SystemExit("a dry or replayed run needs its own VULNSCAN_STATE")
    kev = kev_catalog()
    exclusions = nix_exclusions()
    revision = None
    if FLAKE_HOST and not NIX_CSV:
        system, revision = flake_system()
    else:
        system = os.path.realpath(SYSTEM)
    day = datetime.now(timezone.utc).strftime("%Y-%m-%d")
    out = NIX / day
    out.mkdir(parents=True, exist_ok=True)
    if NIX_GRYPE_UPDATE and not NIX_CSV:
        update_grype_db()
    rows, scanners = vulnxscan(system, out)
    missing = [k for k in NIX_SCANNERS if k not in scanners]
    findings = nix_findings(rows, scanners, kev, exclusions)
    report = {
        "generated": now(),
        "system": system,
        # The flake revision it was built from, for another host's system
        "revision": revision,
        "scanners": scanners,
        "missing": missing,
        "by": {k: sum(r.get(k) == "1" for r in rows) for k in NIX_SCANNERS},
        "findings": findings,
    }
    write_json(out / "report.json", report)
    write_json(NIX / "report.json", report)
    write_nix_metrics(report)

    paging = [f for f in findings if f["kev"] and not f["excluded"]]
    state = read_json(NIX / "alerts.json")
    if state is None:
        # First run: one message for what's already there, not a flood
        state = {"paged": {f["key"]: now() for f in paging}}
        title = f"**{HOST}'s system closure scanning is live.** "
        title += (
            f"{len(paging)} known-exploited findings, not excluded:"
            if paging
            else "No known-exploited findings outside the exclusions."
        )
        # Urgent if the baseline already holds something to act on
        post(
            message(title, [describe_nix(f) for f in paging], report=NIX / "report.json"),
            "security",
            5 if paging else 3,
            ["rotating_light"] if paging else [],
        )
    else:
        new = [f for f in paging if f["key"] not in state["paged"]]
        if new:
            post(
                message(
                    f"**{len(new)} known-exploited vulnerabilities in {HOST}'s system**",
                    [describe_nix(f) for f in new],
                    "False alarm? Add it to security/nix-exclusions.toml with a reason.",
                    report=NIX / "report.json",
                ),
                "security",
                5,
                ["rotating_light"],
            )
        paged = {f["key"]: state["paged"].get(f["key"], now()) for f in paging}
        if missing:
            # A finding only the missing scanner reports isn't resolved, and
            # mustn't page again when that scanner comes back
            paged = state["paged"] | paged
        state["paged"] = paged
    alert_nix_missing(state, missing)
    write_json(NIX / "alerts.json", state)

    cutoff = time.time() - NIX_DAYS * 86400
    for d in NIX.iterdir():
        if d.is_dir() and d.stat().st_mtime < cutoff:
            shutil.rmtree(d)
    built = f"; {FLAKE_HOST} at {revision}" if revision else ""
    log(
        f"{len(findings)} system findings, {sum(f['excluded'] for f in findings)} excluded, "
        f"{len(paging)} known exploited; by scanner {json.dumps(report['by'])}{built}"
    )


def nix_summary_lines():
    """The weekly summary's system-closure part: counts, then the
    known-exploited and Critical findings no exclusion covers."""
    report = read_json(NIX / "report.json")
    if report is None:
        return None, []
    live = [f for f in report["findings"] if not f["excluded"]]
    counts = ", ".join(f"{sum(f['severity'] == s for f in live)} {s}" for s in SEVERITIES[:3])
    title = (
        f"**{HOST}'s system closure** ({counts}; "
        f"{len(report['findings']) - len(live)} excluded), scanned {report['generated'][:10]}"
    )
    if report.get("revision"):
        title += f" as main builds it ({report['revision'][:7]})"
    if report["missing"]:
        title += f"\nMissing from the last scan: {', '.join(report['missing'])}"
    lines = [describe_nix(f) for f in live if f["kev"] or f["severity"] == "Critical"]
    return title, lines


def nix_summary():
    """The weekly summary on a host without the image scan: the system
    closure's message alone."""
    title, lines = nix_summary_lines()
    if title is None:
        raise SystemExit("no system closure report yet; has vulnscan-nix run?")
    post(message(title, lines, report=NIX / "report.json"), "digest")


def notify_failure(unit):
    post(
        {"title": f"vulnscan: {unit} failed on {HOST}", "body": f"See `journalctl -u {unit}`."},
        "alerts",
        4,
        ["warning"],
    )


def main():
    if len(sys.argv) == 2 and sys.argv[1] == "scan":
        # An inventory written mid-scan fires the path unit while this is
        # still running, and systemd drops that trigger; rescan instead
        for _ in range(3):
            before = inventory_snapshot()
            scan()
            if inventory_snapshot() == before:
                break
            log("inventory changed during the scan; rescanning")
    elif len(sys.argv) == 2 and sys.argv[1] == "summary":
        summary()
    elif len(sys.argv) == 3 and sys.argv[1] == "notify-failure":
        notify_failure(sys.argv[2])
    elif len(sys.argv) == 2 and sys.argv[1] == "nix-scan":
        nix_scan()
    elif len(sys.argv) == 2 and sys.argv[1] == "nix-summary":
        nix_summary()
    else:
        raise SystemExit(__doc__)


if __name__ == "__main__":
    main()
