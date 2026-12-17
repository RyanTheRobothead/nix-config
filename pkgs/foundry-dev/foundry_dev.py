#!/usr/bin/env python3
"""foundry-dev: a development Foundry VTT instance per proj project.

`foundry-dev up` inside a project starts a container on the production image
(read from the running production container, so they stay in step), with its
own data directory, bound to localhost. Every worktree under the project's
repos/ that holds a system.json or module.json is bind-mounted into Data/, so
edits show up live (hotReload for CSS, templates and lang). Dependencies the
packages declare in `relationships` that are not mounted are installed from
their manifests into the dev data directory.
"""

from __future__ import annotations

import argparse
import io
import json
import os
import shutil
import socket
import subprocess
import sys
import urllib.request
import zipfile
import zlib
from dataclasses import dataclass
from pathlib import Path

LABEL = "foundry-dev.project"
KINDS = {"system.json": "systems", "module.json": "modules"}
# Only these keys of the production env file reach dev containers: the
# account credentials (to download Foundry and its license) and the admin key.
# Hostname and proxy settings are production's alone.
PASS_ENV = ("FOUNDRY_USERNAME", "FOUNDRY_PASSWORD", "FOUNDRY_ADMIN_KEY", "FOUNDRY_LICENSE_KEY")


class DevError(Exception):
    pass


def info(msg: str) -> None:
    print(msg, file=sys.stderr)


@dataclass
class Config:
    data_root: Path
    cache_dir: Path
    env_file: Path | None
    image: str | None
    prod_container: str | None
    prod_data: Path | None
    bind: str
    base_port: int

    @classmethod
    def load(cls) -> "Config":
        path = Path(os.environ.get("FOUNDRY_DEV_CONFIG", "~/.config/foundry-dev/config.json")).expanduser()
        cfg = json.loads(path.read_text()) if path.exists() else {}

        def opt_path(key: str) -> Path | None:
            return Path(cfg[key]).expanduser() if cfg.get(key) else None

        return cls(
            data_root=Path(cfg.get("dataDir") or "~/.local/share/foundry-dev").expanduser(),
            cache_dir=Path(cfg.get("cacheDir") or "~/.cache/foundry-dev").expanduser(),
            env_file=opt_path("envFile"),
            image=cfg.get("image"),
            prod_container=cfg.get("prodContainer"),
            prod_data=opt_path("prodData"),
            bind=cfg.get("bindAddress", "127.0.0.1"),
            base_port=int(cfg.get("basePort", 31000)),
        )


def run(*args: str, check: bool = True, capture: bool = True, env=None) -> str:
    proc = subprocess.run(
        list(args),
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
        text=True,
        env=env,
    )
    if check and proc.returncode != 0:
        raise DevError(f"{' '.join(args[:3])} … failed:\n{(proc.stderr or '').strip()}")
    return (proc.stdout or "").strip()


def docker(*args: str, **kw) -> str:
    return run("docker", *args, **kw)


# --------------------------------------------------------------------------
# Projects and packages


def project_dir(slug: str | None) -> Path:
    args = ["proj", "path", slug] if slug else ["proj", "here", "--path"]
    try:
        return Path(run(*args))
    except DevError as e:
        raise DevError(str(e).split("\n", 1)[-1] or "not in a project; pass -p <slug>")


@dataclass
class Package:
    id: str
    kind: str  # systems | modules
    path: Path
    manifest: dict


def project_packages(proj: Path) -> list[Package]:
    pkgs = []
    root = proj / "repos"
    if not root.is_dir():
        return pkgs
    for wt in sorted(root.iterdir()):
        for fname, kind in KINDS.items():
            f = wt / fname
            if f.is_file():
                m = json.loads(f.read_text())
                pkgs.append(Package(m.get("id") or m.get("name") or wt.name, kind, wt, m))
    return pkgs


def dependencies(pkgs: list[Package]) -> list[tuple[str, str, str | None]]:
    """(kind, id, manifest URL or None) for relationships not provided by pkgs."""
    have = {(p.kind, p.id) for p in pkgs}
    out = {}
    for p in pkgs:
        rel = p.manifest.get("relationships") or {}
        for key, kind in (("systems", "systems"), ("requires", None)):
            for r in rel.get(key) or []:
                k = kind or (r.get("type", "module") + "s")
                if (k, r["id"]) not in have:
                    out[(k, r["id"])] = r.get("manifest")
    return [(k, i, m) for (k, i), m in out.items()]


def fetch_json(url: str) -> dict:
    with urllib.request.urlopen(url, timeout=60) as r:
        return json.load(r)


def install_package(cfg: Config, data: Path, kind: str, pid: str, manifest_url: str | None) -> None:
    dest = data / "Data" / kind / pid
    if dest.exists():
        return
    if not manifest_url and cfg.prod_data:
        # Production's installed copy knows where its updates come from.
        prod_manifest = cfg.prod_data / "Data" / kind / pid / f"{kind[:-1]}.json"
        if prod_manifest.exists():
            manifest_url = json.loads(prod_manifest.read_text()).get("manifest")
    if not manifest_url:
        info(f"  {kind[:-1]} {pid}: no manifest URL known; install it from the setup screen")
        return
    info(f"  installing {kind[:-1]} {pid} from {manifest_url}")
    manifest = fetch_json(manifest_url)
    download = manifest.get("download")
    if not download:
        raise DevError(f"{manifest_url} has no download URL")
    with urllib.request.urlopen(download, timeout=300) as r:
        blob = r.read()
    tmp = dest.with_name(f".{pid}.partial")
    shutil.rmtree(tmp, ignore_errors=True)
    with zipfile.ZipFile(io.BytesIO(blob)) as z:
        z.extractall(tmp)
    # Some zips wrap everything in one top-level directory.
    entries = list(tmp.iterdir())
    root = entries[0] if len(entries) == 1 and entries[0].is_dir() else tmp
    root.rename(dest)
    shutil.rmtree(tmp, ignore_errors=True)


# --------------------------------------------------------------------------
# Containers


def container_name(slug: str) -> str:
    return f"foundry-dev-{slug}"


def prod_image(cfg: Config) -> str:
    if cfg.prod_container:
        img = docker("inspect", cfg.prod_container, "--format", "{{.Config.Image}}", check=False)
        if img:
            return img
    if cfg.image:
        return cfg.image
    raise DevError("no image: production container not found and no image configured")


def port_free(bind: str, port: int) -> bool:
    with socket.socket(socket.AF_INET6 if ":" in bind else socket.AF_INET) as s:
        try:
            s.bind((bind, port))
            return True
        except OSError:
            return False


def pick_port(cfg: Config, slug: str) -> int:
    start = cfg.base_port + zlib.crc32(slug.encode()) % 500
    for port in range(start, start + 50):
        if port_free(cfg.bind, port):
            return port
    raise DevError(f"no free port near {start}")


def remove_container(cfg: Config, slug: str) -> bool:
    """Stop the project's instance gracefully, remove it, and clear a stale lock."""
    name = container_name(slug)
    existed = bool(docker("ps", "-aq", "--filter", f"name=^{name}$"))
    if existed:
        # A graceful stop lets Foundry release Config/options.json.lock.
        docker("stop", "-t", "30", name, check=False)
        docker("rm", "-f", name, check=False)
    # Only reached with no container left for this data dir, so any lock is stale
    # (a crash or a kill). This is the dev data dir, never production's.
    shutil.rmtree(cfg.data_root / slug / "Config" / "options.json.lock", ignore_errors=True)
    return existed


def published_url(name: str) -> str | None:
    out = docker("port", name, "30000/tcp", check=False)
    if not out:
        return None
    host, port = out.splitlines()[0].rsplit(":", 1)
    host = host.strip("[]")
    if host in ("0.0.0.0", "::"):
        host = "localhost"
    return f"http://{host}:{port}"


def load_env_file(path: Path | None) -> dict:
    if not path or not path.exists():
        return {}
    out = {}
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        if k in PASS_ENV:
            out[k] = v.strip().strip("'\"")
    return out


def signed(path: Path) -> bool:
    try:
        return bool(json.loads(path.read_text()).get("signature"))
    except (OSError, ValueError):
        return False


def reuse_license(cfg: Config, data: Path) -> None:
    """Share one signed license between dev instances, so the EULA is accepted once.

    The first instance whose license you sign in the browser is saved to
    dataDir/license.json and copied into new instances. Production's license is
    never used: it is signed for production's host.
    """
    lic = data / "Config" / "license.json"
    shared = cfg.data_root / "license.json"
    if signed(lic):
        if not signed(shared):
            shutil.copyfile(lic, shared)
            shared.chmod(0o600)
    elif signed(shared):
        shutil.copyfile(shared, lic)
        lic.chmod(0o600)


def cmd_up(cfg: Config, args) -> None:
    proj = project_dir(args.project)
    slug = proj.name
    name = container_name(slug)
    pkgs = project_packages(proj)
    if not pkgs:
        raise DevError(f"no worktree in {proj}/repos has a system.json or module.json")
    data = cfg.data_root / slug
    for sub in ("Data/systems", "Data/modules", "Data/worlds", "Config", "Logs"):
        (data / sub).mkdir(parents=True, exist_ok=True)
    cfg.cache_dir.mkdir(parents=True, exist_ok=True)

    reuse_license(cfg, data)
    deps = dependencies(pkgs)
    if deps:
        info("Dependencies:")
        for kind, pid, url in deps:
            install_package(cfg, data, kind, pid, url)

    env = load_env_file(cfg.env_file)
    if not {"FOUNDRY_USERNAME", "FOUNDRY_PASSWORD"} <= env.keys() and not any(cfg.cache_dir.iterdir()):
        info("warning: no Foundry credentials in the env file and nothing cached; the container cannot download Foundry")

    remove_container(cfg, slug)
    port = args.port or pick_port(cfg, slug)

    cmd = [
        "run", "-d", "--name", name,
        "--label", f"{LABEL}={slug}",
        "--user", f"{os.getuid()}:{os.getgid()}",
        # One stable identity for every dev instance, so a license signed in one
        # is valid in the others.
        "--hostname", "foundry-dev",
        "-p", f"{'[' + cfg.bind + ']' if ':' in cfg.bind else cfg.bind}:{port}:30000",
        "-v", f"{data}:/data",
        "-v", f"{cfg.cache_dir}:/data/container_cache",
        "-e", "CONTAINER_CACHE=/data/container_cache",
        # Lets packages' hotReload flags apply CSS/template/lang edits live.
        "-e", "FOUNDRY_HOT_RELOAD=true",
        "-e", "FOUNDRY_TELEMETRY=false",
    ]
    for p in pkgs:
        target = data / "Data" / p.kind / p.id
        if target.exists() and not target.is_dir():
            target.unlink()
        target.mkdir(parents=True, exist_ok=True)
        cmd += ["-v", f"{p.path}:/data/Data/{p.kind}/{p.id}"]
    for k in env:
        cmd += ["-e", k]  # value comes from our environment, not the command line
    if args.world:
        cmd += ["-e", f"FOUNDRY_WORLD={args.world}"]
    image = prod_image(cfg)
    cmd.append(image)
    docker(*cmd, env={**os.environ, **env})

    info(f"Started {name} ({image.split('@')[0]})")
    for p in pkgs:
        info(f"  {p.kind[:-1]} {p.id} <- {p.path}")
    print(f"http://{cfg.bind if cfg.bind not in ('0.0.0.0', '::') else 'localhost'}:{port}")


def cmd_down(cfg: Config, args) -> None:
    if args.all:
        slugs = docker("ps", "-a", "--filter", f"label={LABEL}", "--format",
                       "{{.Label \"" + LABEL + "\"}}").split()
        for slug in slugs:
            remove_container(cfg, slug)
        info(f"Stopped {len(slugs)} dev instance(s)")
        return
    slug = project_dir(args.project).name
    if remove_container(cfg, slug):
        info(f"Stopped {container_name(slug)}; its data stays in {cfg.data_root / slug}")
    else:
        info(f"{container_name(slug)} is not running")


def cmd_logs(cfg: Config, args) -> None:
    name = container_name(project_dir(args.project).name)
    os.execvp("docker", ["docker", "logs", *(["-f"] if args.follow else []), "--tail", str(args.tail), name])


def cmd_url(cfg: Config, args) -> None:
    name = container_name(project_dir(args.project).name)
    url = published_url(name)
    if not url:
        raise DevError(f"{name} is not running (foundry-dev up)")
    print(url)


def cmd_ls(cfg: Config, args) -> None:
    out = docker("ps", "-a", "--filter", f"label={LABEL}", "--format",
                 "{{.Label \"" + LABEL + "\"}}\t{{.Status}}\t{{.Names}}")
    if not out:
        info("No dev instances")
        return
    for line in out.splitlines():
        slug, status, name = line.split("\t")
        print(f"{slug:<24} {status:<28} {published_url(name) or ''}")


def cmd_seed(cfg: Config, args) -> None:
    if not cfg.prod_data:
        raise DevError("prodData is not configured")
    src = cfg.prod_data / "Data" / "worlds" / args.world
    if not src.is_dir():
        raise DevError(f"no world {args.world!r} in {src.parent}")
    slug = project_dir(args.project).name
    dest = cfg.data_root / slug / "Data" / "worlds" / (args.name or args.world)
    if dest.exists():
        raise DevError(f"{dest} exists; remove it first to reseed")
    dest.parent.mkdir(parents=True, exist_ok=True)
    # A world's databases may be open in production; copying them is a snapshot,
    # which suits a test world. Production is only read.
    shutil.copytree(src, dest, ignore=shutil.ignore_patterns("LOCK"))
    if args.name and (dest / "world.json").exists():
        w = json.loads((dest / "world.json").read_text())
        w["id"] = args.name
        w["title"] = f"{w.get('title', args.world)} (dev)"
        (dest / "world.json").write_text(json.dumps(w, indent=2))
    info(f"Copied world {args.world} to {dest}; `foundry-dev up --world {args.name or args.world}` launches it")


def main() -> int:
    ap = argparse.ArgumentParser(prog="foundry-dev", description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True, metavar="command")

    def add(name, fn, help):
        sp = sub.add_parser(name, help=help, description=help)
        sp.set_defaults(fn=fn)
        if name not in ("ls",):
            sp.add_argument("-p", "--project", help="default: the project you are in")
        return sp

    sp = add("up", cmd_up, "start (or restart) the project's dev instance; prints its URL")
    sp.add_argument("-w", "--world", help="launch this world on start")
    sp.add_argument("--port", type=int)
    sp = add("down", cmd_down, "stop and remove the dev instance (data is kept)")
    sp.add_argument("-a", "--all", action="store_true", help="every dev instance")
    sp = add("logs", cmd_logs, "show the container's logs")
    sp.add_argument("-f", "--follow", action="store_true")
    sp.add_argument("--tail", type=int, default=100)
    add("url", cmd_url, "print the running instance's URL")
    add("ls", cmd_ls, "list dev instances")
    sp = add("seed", cmd_seed, "copy a world from production's data into the dev instance")
    sp.add_argument("world")
    sp.add_argument("-n", "--name", help="id for the copy (default: same as production)")

    args = ap.parse_args()
    if getattr(args, "all", False) and args.project:
        ap.error("--all and --project together")
    try:
        args.fn(Config.load(), args)
    except DevError as e:
        print(f"foundry-dev: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
