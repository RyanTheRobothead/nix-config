#!/usr/bin/env python3
"""proj: projects in ~/projects whose code lives in git worktrees of ~/repos.

A project is a directory holding README.md (YAML frontmatter plus the brief),
a generated VS Code workspace, scratch files, and real git worktrees under
<project>/repos/<name>. The frontmatter is the source of truth for which
worktrees should exist; `proj sync` makes the disk match it.
"""

from __future__ import annotations

import argparse
import datetime
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

from ruamel.yaml import YAML
from ruamel.yaml.comments import CommentedMap, CommentedSeq

SLUG_RE = re.compile(r"^[a-z0-9][a-z0-9._-]*$")
URL_RE = re.compile(r"^([a-z][a-z0-9+.-]*://|[\w.-]+@[\w.-]+:)", re.I)
RESERVED = {"archive"}


class ProjError(Exception):
    pass


def warn(msg: str) -> None:
    print(f"proj: warning: {msg}", file=sys.stderr)


def info(msg: str) -> None:
    print(msg, file=sys.stderr)


def today() -> datetime.date:
    # A date, not a string, so YAML writes it unquoted like a hand-written one.
    return datetime.date.today()


# --------------------------------------------------------------------------
# Configuration


@dataclass
class Config:
    projects: Path
    repos: Path
    worktree_dir: str
    branch_prefix: str
    setup_dir: Path
    hooks_dir: Path | None
    zellij: bool = True
    tab_template: str | None = None
    push: bool = False  # a timer pushes the projects repo (proj itself never pushes it)
    commit: bool = True

    @property
    def state_dir(self) -> Path:
        return Path(os.environ.get("XDG_STATE_HOME") or "~/.local/state").expanduser() / "proj"

    @classmethod
    def load(cls) -> "Config":
        path = Path(
            os.environ.get("PROJ_CONFIG", "~/.config/proj/config.json")
        ).expanduser()
        cfg = {}
        if path.exists():
            cfg = json.loads(path.read_text())

        def p(env: str, key: str, default: str) -> Path:
            return Path(os.environ.get(env) or cfg.get(key) or default).expanduser()

        hooks = os.environ.get("PROJ_HOOKS_DIR") or cfg.get("hooksDir")
        return cls(
            projects=p("PROJ_HOME", "projectsDir", "~/projects"),
            repos=p("REPOS_HOME", "reposDir", "~/repos"),
            worktree_dir=cfg.get("worktreeDir", "repos"),
            branch_prefix=cfg.get("branchPrefix", ""),
            setup_dir=p("PROJ_SETUP_DIR", "setupDir", "~/.config/proj/setup"),
            hooks_dir=Path(hooks).expanduser() if hooks else None,
            zellij=os.environ.get("PROJ_ZELLIJ", "1" if cfg.get("zellij", True) else "0") != "0",
            tab_template=cfg.get("zellijTabTemplate"),
            push=bool(cfg.get("push", False)),
        )


# --------------------------------------------------------------------------
# git


def git(*args: str, cwd: Path | None = None, check: bool = True) -> str:
    proc = subprocess.run(
        ["git", *args],
        cwd=cwd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    if check and proc.returncode != 0:
        where = f" (in {cwd})" if cwd else ""
        raise ProjError(
            f"git {' '.join(args)} failed{where}:\n{proc.stderr.strip()}"
        )
    return proc.stdout.strip()


def git_ok(*args: str, cwd: Path | None = None) -> bool:
    return (
        subprocess.run(
            ["git", *args],
            cwd=cwd,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        ).returncode
        == 0
    )


def is_worktree(path: Path) -> bool:
    return (path / ".git").exists() and git_ok("rev-parse", "--git-dir", cwd=path)


def common_dir(path: Path) -> Path:
    """The repository's shared git dir, for a checkout, worktree or bare repo."""
    out = git("rev-parse", "--path-format=absolute", "--git-common-dir", cwd=path)
    return Path(out)


def repo_root_of(path: Path) -> Path:
    """The ~/repos-style directory a worktree's repository lives in."""
    cd = common_dir(path)
    if cd.name in (".git", ".bare"):
        return cd.parent
    return cd


def remote_name(repo: Path) -> str | None:
    remotes = git("remote", cwd=repo).split()
    if "origin" in remotes:
        return "origin"
    return remotes[0] if remotes else None


def has_ref(repo: Path, ref: str) -> bool:
    return git_ok("rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}", cwd=repo)


def default_base(repo: Path) -> str:
    remote = remote_name(repo)
    candidates = []
    if remote:
        head = git(
            "symbolic-ref", "--quiet", "--short", f"refs/remotes/{remote}/HEAD",
            cwd=repo, check=False,
        )
        if head:
            candidates.append(head)
        candidates += [f"{remote}/main", f"{remote}/master"]
    local = git("symbolic-ref", "--quiet", "--short", "HEAD", cwd=repo, check=False)
    if local:
        candidates.append(local)
    candidates.append("HEAD")
    for ref in candidates:
        if has_ref(repo, ref):
            return ref
    raise ProjError(f"{repo} has no commits yet; make one before adding it to a project")


@dataclass
class WorktreeState:
    exists: bool
    branch: str = ""
    dirty: int = 0
    unpushed: int = 0
    has_remote: bool = True

    @property
    def unsafe(self) -> bool:
        return self.exists and (self.dirty > 0 or self.unpushed > 0)

    def describe(self) -> str:
        if not self.exists:
            return "missing"
        bits = []
        if self.dirty:
            bits.append(f"{self.dirty} uncommitted")
        if self.unpushed:
            where = "on no remote" if self.has_remote else "and repo has no remote"
            bits.append(f"{self.unpushed} commit(s) {where}")
        return ", ".join(bits) or "clean"

    def marker(self) -> str:
        if not self.exists:
            return "!"
        m = ""
        if self.dirty:
            m += "*"
        if self.unpushed:
            m += f"↑{self.unpushed}"
        return m


def worktree_state(path: Path) -> WorktreeState:
    if not is_worktree(path):
        return WorktreeState(exists=False)
    dirty = len(git("status", "--porcelain", cwd=path).splitlines())
    branch = git("branch", "--show-current", cwd=path) or "(detached)"
    has_remote = bool(git("remote", cwd=path))
    unpushed = 0
    if has_ref(path, "HEAD"):
        unpushed = int(git("rev-list", "--count", "HEAD", "--not", "--remotes", cwd=path))
    return WorktreeState(True, branch, dirty, unpushed, has_remote)


# --------------------------------------------------------------------------
# JSON with comments (VS Code workspace and settings files)


def loads_jsonc(text: str):
    out = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c == '"':
            j = i + 1
            while j < n and text[j] != '"':
                j += 2 if text[j] == "\\" else 1
            out.append(text[i : j + 1])
            i = j + 1
        elif text.startswith("//", i):
            while i < n and text[i] != "\n":
                i += 1
        elif text.startswith("/*", i):
            end = text.find("*/", i + 2)
            i = n if end < 0 else end + 2
        else:
            out.append(c)
            i += 1
    cleaned = re.sub(r",(\s*[}\]])", r"\1", "".join(out))
    return json.loads(cleaned)


def update_json_file(path: Path, mutate) -> bool:
    """Apply mutate(dict) to a JSONC file, keeping its other keys. Returns changed."""
    data: dict = {}
    if path.exists():
        try:
            data = loads_jsonc(path.read_text())
        except (json.JSONDecodeError, ValueError) as e:
            warn(f"not rewriting {path}: cannot parse it ({e})")
            return False
    before = json.dumps(data, sort_keys=True)
    mutate(data)
    if path.exists() and json.dumps(data, sort_keys=True) == before:
        return False
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n")
    return True


# --------------------------------------------------------------------------
# zellij: one session per project, named after its slug

# Zellij's default layout: a tab bar above each tab and a status bar below.
DEFAULT_TAB_TEMPLATE = """\
pane size=1 borderless=true {
    plugin location="zellij:tab-bar"
}
children
pane size=2 borderless=true {
    plugin location="zellij:status-bar"
}
"""
SESSION_ENV = ("ZELLIJ", "ZELLIJ_SESSION_NAME", "ZELLIJ_PANE_ID")


SHELLS = {"sh", "bash", "zsh", "fish", "nu", "dash", "ksh", "mksh", "tcsh", "csh", "xonsh", "elvish"}


def _bare_shell(argv: list[str]) -> bool:
    """A shell at its prompt: argv[0] is a shell and the rest are only flags, so
    not `bash ./run.sh` or `zsh -c "make watch"`."""
    if not argv or "-c" in argv[1:]:
        return False
    exe = os.path.basename(argv[0]).lstrip("-")
    login = os.path.basename(os.environ.get("SHELL", ""))
    return (exe in SHELLS or (bool(login) and exe == login)) and all(a.startswith("-") for a in argv[1:])


def _show(argv: list[str]) -> str:
    s = " ".join([os.path.basename(argv[0]), *argv[1:]])
    return s if len(s) <= 40 else s[:39] + "…"


def _in_dir(path: object, roots: set[str]) -> bool:
    """Whether path is inside one of roots, also once they are deleted (Linux
    shows a removed cwd as "<path> (deleted)")."""
    return isinstance(path, str) and any(
        path in (r, r + " (deleted)") or path.startswith(r + "/") for r in roots
    )


def _pane_procs(session: str, panes: set[str]) -> tuple[list[list[str]], set[str]] | None:
    """What runs in these panes of a zellij session, from /proc: zellij reports only
    a pane's foreground process, and closing the tab kills its background and stopped
    jobs too. A pane's processes carry ZELLIJ_SESSION_NAME and ZELLIJ_PANE_ID in their
    environment; their descendants count as well (a job that cleared its environment,
    or sudo, whose environment can't be read). Returns the command lines of those that
    aren't bare shells or proj's own ancestors, and the pane ids seen; None where
    there is no /proc."""
    proc = Path("/proc")
    if not (proc / "self").exists():
        return None
    session_var = f"ZELLIJ_SESSION_NAME={session}".encode()
    table: dict[int, tuple[int, list[str], str | None]] = {}  # pid: (ppid, argv, its pane)
    for d in proc.iterdir():
        if not d.name.isdigit():
            continue
        try:
            ppid = int((d / "stat").read_text().rsplit(")", 1)[1].split()[1])
            argv = [a.decode(errors="replace") for a in (d / "cmdline").read_bytes().split(b"\0") if a]
        except (OSError, ValueError, IndexError):
            continue
        pane = None
        try:
            env = (d / "environ").read_bytes().split(b"\0")
            if session_var in env:
                pane = next((e[15:].decode() for e in env if e.startswith(b"ZELLIJ_PANE_ID=")), None)
        except OSError:
            pass
        table[int(d.name)] = (ppid, argv, pane if pane in panes else None)
    mine, pid = set(), os.getpid()
    while pid in table and pid not in mine:
        mine.add(pid)
        pid = table[pid][0]
    in_pane: dict[int, bool] = {}

    def started_in_pane(pid: int) -> bool:
        chain = []
        while pid in table and pid not in in_pane and table[pid][2] is None:
            chain.append(pid)
            pid = table[pid][0]
        found = in_pane.get(pid, pid in table and table[pid][2] is not None)
        for c in chain:
            in_pane[c] = found
        return found

    busy = [argv for pid, (_, argv, _) in table.items()
            if argv and pid not in mine and not _bare_shell(argv) and started_in_pane(pid)]
    return busy, {pane for _, _, pane in table.values() if pane is not None}


@dataclass
class TabPlan:
    """What to do about a removed worktree's tab: close tab_id, whose terminal
    panes are panes, or (tab_id None) say why not, if anything."""

    tab_id: int | None = None
    panes: frozenset = frozenset()
    why: str = ""


def kdl_str(s: str) -> str:
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


class Zellij:
    """The few zellij commands proj needs. Inert when disabled or not installed.

    Sessions are named after project slugs, but a name alone doesn't make a session
    proj's: the user may have made one by hand. A registry in the state directory
    records the sessions proj started and the project each belongs to; only those
    are ever renamed, deleted or given tabs.
    """

    def __init__(self, cfg: Config):
        self.cfg = cfg
        self.enabled = cfg.zellij and shutil.which("zellij") is not None
        self.registry_file = cfg.state_dir / "zellij.json"
        self._snap: dict[str, str] | None = None
        self._registry: dict | None = None

    def _run(self, *args: str, detach_env: bool = False, timeout: float | None = None) -> subprocess.CompletedProcess:
        env = None
        if detach_env:
            # A server started from inside a session must not think it is nested.
            env = {k: v for k, v in os.environ.items() if k not in SESSION_ENV}
        if args[:1] != ("list-sessions",):
            self._snap = None
        try:
            return subprocess.run(["zellij", *args], capture_output=True, text=True, env=env, timeout=timeout)
        except subprocess.TimeoutExpired:
            return subprocess.CompletedProcess(["zellij", *args], 124, "", f"no answer in {timeout:g}s")
        except OSError as e:
            return subprocess.CompletedProcess(["zellij", *args], 127, "", str(e))

    # what exists ------------------------------------------------------

    def sessions(self) -> dict[str, str]:
        """Session name -> "live" or "exited" (resurrectable). Cached until proj
        next changes a session."""
        if not self.enabled:
            return {}
        if self._snap is None:
            self._snap = {}
            for line in self._run("list-sessions", "--no-formatting").stdout.splitlines():
                name, sep, rest = line.partition(" [Created ")
                if sep:
                    self._snap[name] = "exited" if "EXITED" in rest else "live"
        return self._snap

    def state(self, name: str) -> str | None:
        return self.sessions().get(name)

    @staticmethod
    def inside() -> bool:
        return "ZELLIJ" in os.environ

    @staticmethod
    def current() -> str | None:
        return os.environ.get("ZELLIJ_SESSION_NAME") if "ZELLIJ" in os.environ else None

    def tabs(self, name: str) -> list[str]:
        r = self._run("--session", name, "action", "query-tab-names")
        return r.stdout.splitlines() if r.returncode == 0 else []

    def _list(self, name: str, what: str) -> list[dict] | None:
        """`list-tabs` or `list-panes` as JSON; None if this zellij can't."""
        r = self._run("--session", name, "action", what, "--all", "--json", timeout=10)
        if r.returncode != 0:
            return None
        try:
            data = json.loads(r.stdout)
        except ValueError:
            return None
        if not isinstance(data, list) or not all(isinstance(d, dict) for d in data):
            return None
        return data

    def worktree_tab(self, name: str, tab: str, wt: Path) -> TabPlan:
        """Whether worktree wt's tab can be closed without losing anything: the
        one tab named after it whose terminals are all inside it, all idle shells
        or exited, with no jobs running in them, not the tab proj runs in and not
        the session's last. Asked before the worktree is removed
        and again after, when it must give the same tab and panes."""
        tabs, panes = self._list(name, "list-tabs"), self._list(name, "list-panes")
        if tabs is None or panes is None:
            return TabPlan(why=f"tab {tab} may still be open; close it yourself")
        roots = {str(wt), str(wt.resolve())}
        terminals: dict[object, list[dict]] = {}
        for pane in panes:
            if not pane.get("is_plugin"):
                terminals.setdefault(pane.get("tab_id"), []).append(pane)
        named = [t for t in tabs if t.get("name") == tab]
        # A tab of the same name elsewhere (the project tab, when the slug is the
        # worktree's name) is not the worktree's.
        mine = [t for t in named if all(_in_dir(p.get("pane_cwd"), roots) for p in terminals.get(t.get("tab_id"), []))]
        if not mine:
            return TabPlan(why=f"tab {tab} has a pane outside the worktree; left it open" if named else "")
        if len(mine) > 1:
            return TabPlan(why=f"{len(mine)} tabs named {tab} look like the worktree's; left them open")
        tab_id, own = mine[0].get("tab_id"), terminals.get(mine[0].get("tab_id"), [])
        if not isinstance(tab_id, int):
            return TabPlan(why=f"tab {tab} may still be open; close it yourself")
        if self.current() == name and any(str(p.get("id")) == os.environ.get("ZELLIJ_PANE_ID") for p in own):
            return TabPlan(why=f"tab {tab} is the one proj is running in; close it yourself")
        busy = set()
        for p in own:
            cmd = p.get("pane_command")
            argv = cmd.split() if isinstance(cmd, str) else []
            if not p.get("exited") and not _bare_shell(argv):
                busy.add(_show(argv) if argv else "an unknown command")
        if busy:
            return TabPlan(why=f"tab {tab} is still running {', '.join(sorted(busy))}; close it yourself")
        live_panes = {str(p.get("id")) for p in own if not p.get("exited")}
        scan = _pane_procs(name, live_panes) if live_panes else ([], set())
        if scan is None or not live_panes <= scan[1]:
            # Without /proc, in another pid namespace, or after a rename (the panes
            # keep the old session name), a pane's processes can't be seen.
            return TabPlan(why=f"can't see what runs in tab {tab}, so it's left open; close it yourself")
        if scan[0]:
            shown = ", ".join(sorted({_show(a) for a in scan[0]}))
            return TabPlan(why=f"tab {tab} is left open: {shown} still running in it; close it yourself")
        if len(tabs) == 1:
            return TabPlan(why=f"tab {tab} is the session's only tab; close it yourself")
        return TabPlan(tab_id, frozenset(str(p.get("id")) for p in own))

    def close_tab(self, name: str, tab_id: int) -> bool | None:
        """Close a tab by id: whether it's gone, None if that can't be told.
        close-tab-by-id succeeds for an unknown id, hence the check."""
        if self._run("--session", name, "action", "close-tab-by-id", str(tab_id), timeout=10).returncode != 0:
            return False
        tabs = self._list(name, "list-tabs")
        return None if tabs is None else all(t.get("tab_id") != tab_id for t in tabs)

    # which are proj's ---------------------------------------------------

    def registry(self) -> dict:
        if self._registry is None:
            try:
                self._registry = json.loads(self.registry_file.read_text()).get("sessions", {})
            except (OSError, ValueError):
                self._registry = {}
        return self._registry

    def _save_registry(self) -> None:
        self.registry_file.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.registry_file.with_suffix(".tmp")
        tmp.write_text(json.dumps({"sessions": self.registry()}, indent=2, sort_keys=True) + "\n")
        tmp.replace(self.registry_file)

    def owner(self, name: str) -> dict | None:
        return self.registry().get(name)

    def owns(self, name: str, project: Path) -> bool:
        e = self.owner(name)
        return e is not None and e.get("project") == str(project)

    def record(self, name: str, project: Path, stale: bool = False) -> None:
        self.registry()[name] = {"project": str(project), **({"stale": True} if stale else {})}
        self._save_registry()

    def forget(self, name: str) -> None:
        if self.registry().pop(name, None) is not None:
            self._save_registry()

    def mine(self, name: str, project: Path) -> str | None:
        """The state of the session, if proj started it for this project."""
        return self.state(name) if self.owns(name, project) else None

    # changes ------------------------------------------------------------

    def start(self, name: str, layout: Path | None, cwd: Path) -> None:
        """Start a session in the background, or resurrect an exited one."""
        args = ["attach", "--create-background", name]
        if layout is not None:
            args += ["options", "--default-layout", str(layout), "--default-cwd", str(cwd)]
        r = self._run(*args, detach_env=True)
        if r.returncode != 0 and "already exists" not in r.stderr + r.stdout:
            raise ProjError(f"zellij could not start session {name}: {(r.stderr or r.stdout).strip()}")

    def action(self, name: str, *args: str) -> bool:
        r = self._run("--session", name, "action", *args)
        if r.returncode != 0:
            warn(f"zellij {' '.join(args[:1])} in session {name}: {(r.stderr or r.stdout).strip()}")
        return r.returncode == 0

    def delete(self, name: str) -> bool:
        """Delete an exited session's saved state. Never touches a live one."""
        ok = self._run("delete-session", name).returncode == 0
        if ok:
            self.forget(name)
        return ok


# --------------------------------------------------------------------------
# Projects

yaml = YAML()
yaml.preserve_quotes = True
yaml.width = 4096
yaml.indent(mapping=2, sequence=4, offset=2)

REPO_KEYS = ("name", "repo", "remote", "branch", "base")


class Project:
    def __init__(self, cfg: Config, path: Path):
        self.cfg = cfg
        self.path = path
        self.slug = path.name
        self.readme = path / "README.md"
        self.fm: CommentedMap = CommentedMap()
        self.body = ""
        self._loaded_text = ""
        if self.readme.exists():
            self._load()

    @property
    def archived(self) -> bool:
        return self.path.parent.name == "archive"

    @property
    def workspace_file(self) -> Path:
        return self.path / f"{self.slug}.code-workspace"

    def _load(self) -> None:
        text = self.readme.read_text()
        self._loaded_text = text
        if text.startswith("---\n"):
            end = text.find("\n---\n", 4)
            if end < 0 and text.endswith("\n---"):
                end = len(text) - 4
            if end >= 0:
                fm = yaml.load(text[4 : end + 1]) or CommentedMap()
                if not isinstance(fm, dict):
                    raise ProjError(f"{self.readme}: frontmatter is not a mapping")
                self.fm = fm
                self.body = text[end + 5 :]
                return
        self.body = text

    def render(self) -> str:
        buf = io.StringIO()
        yaml.dump(self.fm, buf)
        return f"---\n{buf.getvalue()}---\n{self.body}"

    def save(self) -> bool:
        """Write README.md if it changed, bumping `updated`. Returns changed."""
        if self.render() == self._loaded_text:
            return False
        self.fm["updated"] = today()
        text = self.render()
        self.readme.write_text(text)
        self._loaded_text = text
        return True

    # repos -----------------------------------------------------------

    @property
    def repos(self) -> CommentedSeq:
        repos = self.fm.get("repos")
        if not isinstance(repos, list):
            repos = CommentedSeq()
            self.fm["repos"] = repos
        return repos

    def entry(self, name: str) -> dict | None:
        for e in self.repos:
            if isinstance(e, dict) and e.get("name") == name:
                return e
        return None

    def worktree_path(self, name: str) -> Path:
        return self.path / self.cfg.worktree_dir / name

    def repo_path(self, entry: dict) -> Path:
        ref = str(entry.get("repo") or entry["name"])
        p = Path(ref).expanduser()
        return p if p.is_absolute() else self.cfg.repos / ref

    # generated files -------------------------------------------------

    def write_generated(self) -> list[Path]:
        """Refresh the workspace, folder settings and CLAUDE.md. Returns changed files."""
        changed = []
        wtdir = self.cfg.worktree_dir

        def workspace(data: dict) -> None:
            folders = [{"name": f"{self.slug} (project)", "path": "."}]
            for e in self.repos:
                if isinstance(e, dict) and e.get("name"):
                    folders.append(
                        {"name": str(e["name"]), "path": f"{wtdir}/{e['name']}"}
                    )
            data["folders"] = folders
            data.setdefault("settings", {})

        if update_json_file(self.workspace_file, workspace):
            changed.append(self.workspace_file)

        # Hide the worktrees inside the project's own folder entry: they are
        # already listed as workspace folders of their own.
        settings = self.path / ".vscode" / "settings.json"

        def hide(data: dict) -> None:
            data.setdefault("files.exclude", {})[wtdir] = True

        if update_json_file(settings, hide):
            changed.append(settings)

        claude = self.path / "CLAUDE.md"
        if not claude.exists():
            claude.write_text(
                "<!-- Created by proj: agents started in this project read its brief. -->\n"
                "@README.md\n"
            )
            changed.append(claude)
        return changed


    @property
    def session(self) -> str:
        return self.slug

    def names(self) -> list[str]:
        return [str(e["name"]) for e in self.repos if isinstance(e, dict) and e.get("name")]

    def zellij_layout(self) -> Path:
        """The project's own zellij.kdl, else a generated layout: a tab for the
        project directory, then one per worktree."""
        own = self.path / "zellij.kdl"
        if own.exists():
            return own
        template = self.cfg.tab_template if self.cfg.tab_template is not None else DEFAULT_TAB_TEMPLATE
        lines = ["layout {", f"    cwd {kdl_str(str(self.path))}"]
        if template.strip():
            lines.append("    default_tab_template {")
            lines += [f"        {l}" if l.strip() else "" for l in template.strip().splitlines()]
            lines.append("    }")
        lines.append(f"    tab name={kdl_str(self.slug)} focus=true")
        for name in self.names():
            rel = f"{self.cfg.worktree_dir}/{name}"
            lines.append(f"    tab name={kdl_str(name)} cwd={kdl_str(rel)}")
        lines.append("}")
        cache = Path(os.environ.get("XDG_CACHE_HOME") or "~/.cache").expanduser() / "proj" / "zellij"
        cache.mkdir(parents=True, exist_ok=True)
        key = hashlib.sha1(str(self.path).encode()).hexdigest()[:8]
        out = cache / f"{self.slug}-{key}.kdl"
        out.write_text("\n".join(lines) + "\n")
        return out


# --------------------------------------------------------------------------
# The workspace of projects


class Workspace:
    def __init__(self, cfg: Config):
        self.cfg = cfg
        self.zellij = Zellij(cfg)

    # lookup ----------------------------------------------------------

    def all_projects(self, archived: bool = False) -> list[Project]:
        roots = [self.cfg.projects]
        if archived:
            roots.append(self.cfg.projects / "archive")
        out = []
        for root in roots:
            if not root.is_dir():
                continue
            for d in sorted(root.iterdir()):
                if d.is_dir() and (d / "README.md").exists() and d.name not in RESERVED:
                    out.append(Project(self.cfg, d))
        return out

    def find(self, slug: str | None, archived: bool = False) -> Project:
        if slug is None:
            return self.here()
        for root in (self.cfg.projects, self.cfg.projects / "archive"):
            d = root / slug
            if d.is_dir() and (d / "README.md").exists():
                p = Project(self.cfg, d)
                if p.archived and not archived:
                    raise ProjError(f"project {slug} is archived (proj unarchive {slug})")
                return p
        raise ProjError(f"no project {slug!r} in {self.cfg.projects}")

    def here(self) -> Project:
        cwd = Path.cwd().resolve()
        root = self.cfg.projects.resolve()
        try:
            parts = cwd.relative_to(root).parts
        except ValueError:
            raise ProjError(f"not inside a project under {self.cfg.projects}; name one")
        if parts and parts[0] == "archive" and len(parts) > 1:
            return Project(self.cfg, self.cfg.projects / "archive" / parts[1])
        if parts and parts[0] not in RESERVED and not parts[0].startswith("."):
            d = self.cfg.projects / parts[0]
            if (d / "README.md").exists():
                return Project(self.cfg, d)
        raise ProjError(f"not inside a project under {self.cfg.projects}; name one")

    # the projects repo -----------------------------------------------

    def is_repo(self) -> bool:
        return (self.cfg.projects / ".git").exists()

    def commit(self, paths: list[Path], message: str) -> None:
        if not self.cfg.commit or not self.is_repo() or not paths:
            return
        root = self.cfg.projects
        rels = sorted({str(p.relative_to(root)) for p in paths})
        # Never stage a worktree as an embedded repo, even if .gitignore lost it.
        exclude = f":(exclude,glob)**/{self.cfg.worktree_dir}/**"
        git("add", "-A", "--", *rels, exclude, cwd=root)
        staged = git("diff", "--cached", "--name-only", "--", *rels, cwd=root)
        if not staged:
            return
        proc = subprocess.run(
            ["git", "commit", "-q", "-m", message, "--", *rels],
            cwd=root, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        )
        if proc.returncode != 0:
            warn(f"could not commit to {root}; changes are staged:\n{proc.stdout.strip()}")

    # repos -------------------------------------------------------------

    def repo_ref(self, repo: Path) -> str:
        """How the frontmatter names a repo: its ~/repos entry, else its path."""
        real = repo.resolve()
        if self.cfg.repos.is_dir():
            direct = self.cfg.repos / repo.name
            candidates = [direct] + sorted(self.cfg.repos.iterdir())
            for child in candidates:
                if child.exists() and child.resolve() == real:
                    return child.name
        return str(repo)

    def clone(self, url: str, name: str | None = None) -> Path:
        name = name or re.sub(r"\.git$", "", url.rstrip("/").rsplit("/", 1)[-1].rsplit(":", 1)[-1])
        dest = self.cfg.repos / name
        if dest.exists():
            raise ProjError(f"{dest} already exists")
        dest.mkdir(parents=True)
        try:
            info(f"Cloning {url} into {dest}/.bare")
            git("clone", "--bare", "--quiet", url, str(dest / ".bare"))
            (dest / ".git").write_text("gitdir: ./.bare\n")
            git("config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*", cwd=dest)
            git("fetch", "--quiet", "origin", cwd=dest)
            git("remote", "set-head", "origin", "--auto", cwd=dest, check=False)
        except ProjError:
            shutil.rmtree(dest, ignore_errors=True)
            raise
        return dest

    def resolve_repo(self, spec: str) -> Path:
        if URL_RE.match(spec):
            name = re.sub(r"\.git$", "", spec.rstrip("/").rsplit("/", 1)[-1].rsplit(":", 1)[-1])
            dest = self.cfg.repos / name
            return dest if dest.exists() else self.clone(spec)
        p = Path(spec).expanduser()
        if not p.is_absolute():
            p = self.cfg.repos / spec
        if not p.exists():
            raise ProjError(f"no repo {spec!r}: {p} does not exist (proj clone <url> fetches one)")
        if not git_ok("rev-parse", "--git-dir", cwd=p):
            raise ProjError(f"{p} is not a git repository")
        return p

    # worktrees ---------------------------------------------------------

    def create_worktree(
        self, repo: Path, wt: Path, branch: str, base: str | None, fetch: bool
    ) -> str | None:
        """Check out `branch` at `wt`. Returns the base used if the branch is new."""
        remote = remote_name(repo)
        if fetch and remote:
            if not git_ok("fetch", "--quiet", remote, cwd=repo):
                warn(f"could not fetch {remote} in {repo}; using what is already there")
        wt.parent.mkdir(parents=True, exist_ok=True)
        if has_ref(repo, f"refs/heads/{branch}"):
            git("worktree", "add", "--quiet", str(wt), branch, cwd=repo)
            return None
        if remote and has_ref(repo, f"refs/remotes/{remote}/{branch}"):
            git("worktree", "add", "--quiet", "--track", "-b", branch, str(wt),
                f"{remote}/{branch}", cwd=repo)
            return None
        base = base or default_base(repo)
        # --no-track: the new branch must not push to its base; push.autoSetupRemote
        # (or `git push -u`) gives it an upstream of its own name on first push.
        git("worktree", "add", "--quiet", "--no-track", "-b", branch, str(wt), base, cwd=repo)
        return base

    def run_setup(self, project: Project, repo: Path, wt: Path) -> None:
        # The default hook runs for every repo, then the repo's own hook, if any.
        name = self.repo_ref(repo).rsplit("/", 1)[-1]
        hooks = [
            h for h in (self.cfg.setup_dir / "default", self.cfg.setup_dir / name)
            if h.is_file() and os.access(h, os.X_OK)
        ]
        if not hooks:
            return
        main = ""
        for line in git("worktree", "list", "--porcelain", cwd=repo).splitlines():
            if line.startswith("worktree "):
                main = line[len("worktree "):]
                break
        if (Path(main) / ".bare").exists() or git("rev-parse", "--is-bare-repository", cwd=repo) == "true":
            main = ""
        env = dict(
            os.environ,
            PROJ_SLUG=project.slug,
            PROJ_DIR=str(project.path),
            PROJ_REPO=str(repo),
            PROJ_WORKTREE=str(wt),
            PROJ_MAIN_CHECKOUT=main,
        )
        for hook in hooks:
            info(f"Running setup hook {hook}")
            if subprocess.run([str(hook)], cwd=wt, env=env).returncode != 0:
                warn(f"setup hook {hook} failed; the worktree is in place regardless")
                break

    def remove_worktree(self, project: Project, name: str, force: bool) -> None:
        wt = project.worktree_path(name)
        state = worktree_state(wt)
        if state.unsafe and not force:
            entry = project.entry(name) or {}
            raise ProjError(
                f"{project.slug}/{name}: {state.describe()}.\n"
                f"  Commit or push first, or pass --force. Committed work stays on branch "
                f"{state.branch or entry.get('branch')} in {project.repo_path(entry) if entry else 'its repo'}; "
                f"--force discards uncommitted changes."
            )
        if state.exists:
            repo = repo_root_of(wt)
            args = ["worktree", "remove"] + (["--force", "--force"] if force else []) + [str(wt)]
            git(*args, cwd=repo)
        elif wt.exists():
            if any(wt.iterdir()) and not force:
                raise ProjError(f"{wt} exists but is not a git worktree; move it away or pass --force")
            shutil.rmtree(wt)
        parent = wt.parent
        if parent.is_dir() and not any(parent.iterdir()):
            parent.rmdir()


# --------------------------------------------------------------------------
# Commands


def cmd_init(ws: Workspace, args) -> None:
    root = ws.cfg.projects
    root.mkdir(parents=True, exist_ok=True)
    created = []
    if not ws.is_repo():
        git("init", "--quiet", cwd=root)
        info(f"Initialized git repository in {root}")
    gi = root / ".gitignore"
    if not gi.exists():
        wtd = ws.cfg.worktree_dir
        gi.write_text(
            "# Worktrees are real checkouts; their own repos track them.\n"
            f"/*/{wtd}/\n"
            f"/archive/*/{wtd}/\n"
            "# Never committed: secrets, credentials and private data go here.\n"
            "scratch/private/\n"
            "**/scratch/private/\n"
            ".env\n"
            ".DS_Store\n"
        )
        created.append(gi)
    if ws.cfg.hooks_dir:
        current = git("config", "--local", "core.hooksPath", cwd=root, check=False)
        if current != str(ws.cfg.hooks_dir):
            git("config", "--local", "core.hooksPath", str(ws.cfg.hooks_dir), cwd=root)
    ws.commit(created, "proj: init")


def cmd_new(ws: Workspace, args) -> None:
    slug = args.slug
    if not SLUG_RE.match(slug) or slug in RESERVED:
        raise ProjError(f"bad slug {slug!r}: use lowercase letters, digits, '.', '_' and '-'")
    path = ws.cfg.projects / slug
    if path.exists() or (ws.cfg.projects / "archive" / slug).exists():
        raise ProjError(f"project {slug} already exists")
    # Resolve repos first, so a typo doesn't leave a half-made project behind.
    for spec in args.repo or []:
        ws.resolve_repo(spec)
    path.mkdir(parents=True)
    (path / "scratch").mkdir()
    title = args.title or slug.replace("-", " ").replace("_", " ").capitalize()
    p = Project(ws.cfg, path)
    p.fm = CommentedMap(
        title=title,
        status="active",
        created=today(),
        updated=today(),
        tags=CommentedSeq(),
        links=CommentedSeq(),
        repos=CommentedSeq(),
    )
    for k in ("tags", "links", "repos"):
        p.fm[k].fa.set_flow_style()
    brief = args.description or "_What is this project for, and what does done look like?_"
    p.body = f"# {title}\n\n## Brief\n\n{brief}\n\n## Notes\n\n"
    p.readme.write_text(p.render())
    p._loaded_text = p.readme.read_text()
    for spec in args.repo or []:
        _add_repo(ws, p, spec, None, None, None, fetch=not args.no_fetch)
    p.save()
    p.write_generated()
    ws.commit([path], f"proj: new {slug}")
    print(path)


def _add_repo(ws, p: Project, spec, name, branch, base, fetch) -> Path:
    repo = ws.resolve_repo(spec)
    name = name or repo.name
    if p.entry(name):
        raise ProjError(f"{p.slug} already has a repo named {name}")
    wt = p.worktree_path(name)
    if wt.exists():
        raise ProjError(f"{wt} already exists")
    branch = branch or f"{ws.cfg.branch_prefix}{p.slug}"
    used_base = ws.create_worktree(repo, wt, branch, base, fetch)
    entry = CommentedMap(name=name, repo=ws.repo_ref(repo))
    remote = remote_name(repo)
    if remote:
        entry["remote"] = git("remote", "get-url", remote, cwd=repo)
    entry["branch"] = branch
    if used_base:
        entry["base"] = used_base
    if p.repos.fa.flow_style():
        p.repos.fa.set_block_style()
    p.repos.append(entry)
    ws.run_setup(p, repo, wt)
    info(f"{p.slug}: {name} on branch {branch}{f' from {used_base}' if used_base else ''} at {wt}")
    return wt


def cmd_add_repo(ws: Workspace, args) -> None:
    p = ws.find(args.project)
    wt = _add_repo(ws, p, args.repo, args.name, args.branch, args.base, fetch=not args.no_fetch)
    p.save()
    changed = p.write_generated()
    ws.commit([p.readme, *changed], f"proj: {p.slug}: add {wt.name}")
    state = ws.zellij.mine(p.session, p.path)
    if state == "live":
        if ws.zellij.action(p.session, "new-tab", "--name", wt.name, "--cwd", str(wt), "--no-focus"):
            info(f"{p.slug}: opened tab {wt.name} in zellij session {p.session}")
    elif state == "exited":
        info(f"{p.slug}: zellij session {p.session} gets a tab for {wt.name} when proj session resurrects it")
    print(wt)


def _remove_repo(ws: Workspace, p: Project, name: str, force: bool, verb: str) -> None:
    entry = p.entry(name)
    wt = p.worktree_path(name)
    if entry is None and not wt.exists():
        raise ProjError(f"{p.slug} has no repo named {name}")
    z = ws.zellij
    live = z.mine(p.session, p.path) == "live"
    # The tab is judged while the worktree exists, and again once it's gone: in
    # between, a command can start in it, or it can close and its id be reused.
    before = z.worktree_tab(p.session, name, wt) if live else TabPlan()
    ws.remove_worktree(p, name, force)
    if entry is not None:
        p.repos.remove(entry)
    p.save()
    changed = p.write_generated()
    ws.commit([p.readme, *changed], f"proj: {p.slug}: {verb} {name}")
    info(f"{p.slug}: removed worktree {name} (its branch is kept)")
    plan = before
    if before.tab_id is not None:
        plan = z.worktree_tab(p.session, name, wt)
        if plan.tab_id is not None and (plan.tab_id, plan.panes) != (before.tab_id, before.panes):
            plan = TabPlan(why=f"tab {name} changed while the worktree was removed; left it open")
    if plan.tab_id is not None:
        closed = z.close_tab(p.session, plan.tab_id)
        if closed:
            info(f"{p.slug}: closed tab {name} in zellij session {p.session}")
        elif closed is None:
            info(f"{p.slug}: zellij session {p.session}: asked it to close tab {name}, but couldn't check")
        else:
            warn(f"zellij session {p.session}: could not close tab {name}; close it yourself")
    elif plan.why:
        info(f"{p.slug}: zellij session {p.session}: {plan.why}")


def cmd_rm_repo(ws: Workspace, args) -> None:
    _remove_repo(ws, ws.find(args.project), args.name, args.force, "remove")


def _merged_by_merge_commit(repo: Path, tip: str, base: str) -> bool:
    """Whether tip is the second parent of a merge on base's first-parent line:
    what merging its PR with a merge commit makes."""
    out = git("log", "--first-parent", "--merges", "-n", "5000", "--format=%P", base, cwd=repo)
    return any(tip in line.split()[1:] for line in out.splitlines())


def cmd_done(ws: Workspace, args) -> None:
    """Finish a merged change: delete its remote branch and remove its worktree.

    Deliberately narrow, since it deletes a remote branch: only a branch proj
    created for this worktree, merged with a merge commit into the remote's
    actual default branch, with nothing on the remote branch beyond that."""
    p = ws.find(args.project)
    name = args.name
    wt = p.worktree_path(name)
    entry = p.entry(name)
    if entry is None or not is_worktree(wt):
        raise ProjError(f"{p.slug} has no worktree named {name}")
    branch = git("branch", "--show-current", cwd=wt)
    if not branch or branch != str(entry.get("branch", "")):
        raise ProjError(f"{p.slug}/{name} is on {branch or 'a detached HEAD'}, not its recorded branch "
                        f"{entry.get('branch')}; use rm-repo")
    if "base" not in entry:
        raise ProjError(f"{p.slug}/{name}: proj didn't create {branch}, so it won't delete it; use rm-repo")
    remote = git("config", f"branch.{branch}.remote", cwd=wt, check=False) or remote_name(wt)
    if not remote:
        raise ProjError(f"{p.slug}/{name} has no remote; use rm-repo")
    state = worktree_state(wt)
    if state.unsafe:
        raise ProjError(f"{p.slug}/{name}: {state.describe()}; deal with it, or use rm-repo")
    git("fetch", "--quiet", "--prune", remote, cwd=wt)
    # The remote's real default branch: a local origin/HEAD can be stale.
    head = git("ls-remote", "--symref", remote, "HEAD", cwd=wt, check=False)
    m = re.search(r"^ref: refs/heads/(\S+)\tHEAD$", head, re.M)
    if not m:
        raise ProjError(f"could not find {remote}'s default branch")
    base = f"{remote}/{m.group(1)}"
    if m.group(1) == branch:
        raise ProjError(f"{p.slug}/{name} is on the default branch {base}; use rm-repo")
    local = git("rev-parse", "HEAD", cwd=wt)
    remote_ref = f"refs/remotes/{remote}/{branch}"
    remote_tip = git("rev-parse", remote_ref, cwd=wt) if has_ref(wt, remote_ref) else None
    if remote_tip and remote_tip != local:
        # Not what this worktree pushed: someone else's commits, or another branch
        # of the same name that proj never made.
        raise ProjError(
            f"{p.slug}/{name}: {remote}/{branch} is at {remote_tip[:7]} but the worktree is at "
            f"{local[:7]}; pull or reconcile first, or use rm-repo"
        )
    tip = local
    if not git_ok("merge-base", "--is-ancestor", local, base, cwd=wt) or not _merged_by_merge_commit(wt, tip, base):
        raise ProjError(
            f"{p.slug}/{name}: {branch} (at {tip[:7]}) has not been merged into {base} with a merge "
            f"commit; merge its PR first, or use rm-repo"
        )
    repo = repo_root_of(wt)
    ignored = [l[3:] for l in git("status", "--porcelain", "--ignored=matching", cwd=wt).splitlines()
               if l.startswith("!! ")]
    if remote_tip and not args.keep_remote:
        # The lease makes the push fail if anything landed on the branch since the fetch.
        r = subprocess.run(
            ["git", "push", "--quiet", f"--force-with-lease=refs/heads/{branch}:{remote_tip}",
             remote, "--delete", branch],
            cwd=repo, capture_output=True, text=True,
        )
        if r.returncode != 0:
            raise ProjError(f"could not delete {branch} on {remote}, so the worktree is kept; "
                            f"rerun proj done once that's fixed:\n{(r.stderr or r.stdout).strip()}")
        info(f"{p.slug}: deleted {branch} on {remote}")
    _remove_repo(ws, p, name, False, "done")
    if ignored:
        info(f"{p.slug}: removed with it, being gitignored: {', '.join(ignored)}")


def _sync(ws: Workspace, p: Project, fetch: bool) -> list[Path]:
    wtroot = p.path / ws.cfg.worktree_dir
    listed = set()
    for e in list(p.repos):
        if not isinstance(e, dict) or not e.get("name"):
            warn(f"{p.slug}: skipping malformed repos entry {e!r}")
            continue
        name = str(e["name"])
        listed.add(name)
        wt = p.worktree_path(name)
        if is_worktree(wt):
            # Fixes the repo's link back to this worktree after a move.
            git("worktree", "repair", cwd=wt, check=False)
            continue
        if p.archived:
            continue
        repo = p.repo_path(e)
        if not repo.exists():
            if not e.get("remote"):
                warn(f"{p.slug}/{name}: {repo} is missing and no remote is recorded")
                continue
            repo = ws.clone(str(e["remote"]), repo.name)
        if wt.exists() and any(wt.iterdir()):
            warn(f"{p.slug}/{name}: {wt} exists but is not a worktree; leaving it alone")
            continue
        if wt.exists():
            wt.rmdir()
        git("worktree", "prune", cwd=repo, check=False)
        branch = str(e.get("branch") or f"{ws.cfg.branch_prefix}{p.slug}")
        used = ws.create_worktree(repo, wt, branch, e.get("base"), fetch)
        if used:
            warn(f"{p.slug}/{name}: branch {branch} was not found; created it from {used}")
        else:
            info(f"{p.slug}/{name}: recreated worktree on {branch}")
        ws.run_setup(p, repo, wt)
    # Adopt worktrees that were made by hand.
    if wtroot.is_dir():
        for d in sorted(wtroot.iterdir()):
            if d.name in listed or not is_worktree(d):
                continue
            repo = repo_root_of(d)
            entry = CommentedMap(name=d.name, repo=ws.repo_ref(repo))
            remote = remote_name(repo)
            if remote:
                entry["remote"] = git("remote", "get-url", remote, cwd=repo)
            entry["branch"] = git("branch", "--show-current", cwd=d)
            if p.repos.fa.flow_style():
                p.repos.fa.set_block_style()
            p.repos.append(entry)
            info(f"{p.slug}: adopted worktree {d.name} ({entry['branch']})")
    changed = [p.readme] if p.save() else []
    return changed + p.write_generated()


def cmd_sync(ws: Workspace, args) -> None:
    projects = [ws.find(args.project, archived=True)] if args.project else ws.all_projects(archived=True)
    for p in projects:
        changed = _sync(ws, p, fetch=not args.no_fetch)
        ws.commit(changed, f"proj: sync {p.slug}")


def cmd_archive(ws: Workspace, args) -> None:
    p = ws.find(args.project)
    problems = []
    for e in p.repos:
        if isinstance(e, dict) and e.get("name"):
            st = worktree_state(p.worktree_path(str(e["name"])))
            if st.unsafe:
                problems.append(f"  {e['name']}: {st.describe()}")
    if problems and not args.force:
        raise ProjError(
            f"{p.slug} has work that is not safely pushed:\n" + "\n".join(problems)
            + "\nPush it, or pass --force (uncommitted changes are discarded; branches are kept)."
        )
    for e in p.repos:
        if isinstance(e, dict) and e.get("name"):
            ws.remove_worktree(p, str(e["name"]), force=True)
    p.fm["status"] = "archived"
    p.fm["archived"] = today()
    p.save()
    dest = ws.cfg.projects / "archive" / p.slug
    if dest.exists():
        raise ProjError(f"{dest} already exists")
    dest.parent.mkdir(exist_ok=True)
    old = p.path
    session = ws.zellij.mine(p.session, old)
    p.path.rename(dest)
    ws.commit([old, dest], f"proj: archive {p.slug}")
    info(f"Archived {p.slug} to {dest}; `proj unarchive {p.slug}` brings it back")
    if session == "exited" and ws.zellij.delete(p.session):
        info(f"Deleted the saved zellij session {p.session}")
    elif session == "live":
        # Still the archived project's, so a new project with this slug won't take it over.
        ws.zellij.record(p.session, dest)
        info(f"zellij session {p.session} is still running; end it with `zellij delete-session --force {p.session}`")


def cmd_unarchive(ws: Workspace, args) -> None:
    src = ws.cfg.projects / "archive" / args.project
    if not (src / "README.md").exists():
        raise ProjError(f"no archived project {args.project}")
    dest = ws.cfg.projects / args.project
    if dest.exists():
        raise ProjError(f"{dest} already exists")
    src.rename(dest)
    p = Project(ws.cfg, dest)
    if ws.zellij.owns(p.session, src):
        ws.zellij.record(p.session, dest)
    p.fm["status"] = "active"
    p.fm.pop("archived", None)
    _sync(ws, p, fetch=not args.no_fetch)
    ws.commit([src, dest], f"proj: unarchive {p.slug}")
    print(dest)


def cmd_mv(ws: Workspace, args) -> None:
    p = ws.find(args.old)
    new = args.new
    if not SLUG_RE.match(new) or new in RESERVED:
        raise ProjError(f"bad slug {new!r}")
    dest = ws.cfg.projects / new
    if dest.exists() or (ws.cfg.projects / "archive" / new).exists():
        raise ProjError(f"project {new} already exists")
    old_ws = p.workspace_file
    old = p.path
    old_session = p.session
    session = ws.zellij.mine(old_session, old)
    old.rename(dest)
    p = Project(ws.cfg, dest)
    if old_ws.name != p.workspace_file.name and (dest / old_ws.name).exists():
        (dest / old_ws.name).rename(p.workspace_file)
    for e in p.repos:
        if isinstance(e, dict) and e.get("name"):
            wt = p.worktree_path(str(e["name"]))
            if (wt / ".git").exists():
                git("worktree", "repair", cwd=wt)
    p.write_generated()
    ws.commit([old, dest], f"proj: mv {args.old} {new}")
    info(f"Renamed {args.old} to {new}; branches keep their names")
    z, new_session = ws.zellij, p.session
    if session == "live":
        # zellij renames onto a taken name, orphaning the other session's server.
        if z.state(new_session):
            z.forget(old_session)
            warn(f"zellij session {old_session} keeps its name: a session named {new_session} exists")
        elif z.action(old_session, "rename-session", new_session):
            z.forget(old_session)
            # Its saved layout has the old paths: rebuild rather than resurrect it.
            z.record(new_session, dest, stale=True)
            info(f"Renamed zellij session {old_session} to {new_session}; its shells are still in the old paths")
    elif session == "exited" and z.delete(old_session):
        info(f"Deleted the saved zellij session {old_session}: its paths are stale")
    print(dest)


def _row(p: Project, z: Zellij | None = None) -> dict:
    repos = []
    for e in p.repos:
        if isinstance(e, dict) and e.get("name"):
            st = worktree_state(p.worktree_path(str(e["name"])))
            repos.append(
                {
                    "name": str(e["name"]),
                    "repo": str(e.get("repo", "")),
                    "branch": st.branch or str(e.get("branch", "")),
                    "path": str(p.worktree_path(str(e["name"]))),
                    "exists": st.exists,
                    "dirty": st.dirty,
                    "unpushed": st.unpushed,
                    "state": st.describe() if not p.archived else "archived",
                    "marker": st.marker() if not p.archived else "",
                }
            )
    return {
        "slug": p.slug,
        "title": str(p.fm.get("title", p.slug)),
        "status": str(p.fm.get("status", "")),
        "path": str(p.path),
        "session": z.mine(p.session, p.path) if z else None,
        "repos": repos,
    }


def cmd_ls(ws: Workspace, args) -> None:
    projects = ws.all_projects(archived=args.all)
    if args.status:
        projects = [p for p in projects if str(p.fm.get("status")) == args.status]
    if args.slugs:
        for p in projects:
            print(p.slug)
        return
    rows = [_row(p, ws.zellij) for p in projects]
    if args.json:
        print(json.dumps(rows, indent=2))
        return
    if not rows:
        info(f"No projects in {ws.cfg.projects} (proj new <slug>)")
        return
    w = max(len(r["slug"]) for r in rows)
    sw = max(len(r["status"]) for r in rows)
    dot = {"live": "●", "exited": "○"}
    zcol = ws.zellij.enabled
    for r in rows:
        repos = " ".join(f"{x['name']}{x['marker']}" for x in r["repos"])
        z = f"{dot.get(r['session'], ' ')} " if zcol else ""
        print(f"{z}{r['slug']:<{w}}  {r['status']:<{sw}}  {r['title']}" + (f"  [{repos}]" if repos else ""))
    legend = []
    if any(x["marker"] for r in rows for x in r["repos"]):
        legend.append("* uncommitted changes   ↑n commits on no remote   ! worktree missing (proj sync)")
    if zcol and any(r["session"] for r in rows):
        legend.append("● zellij session running   ○ saved session (proj session resurrects it)")
    if legend:
        print("\n" + "\n".join(legend))


def cmd_status(ws: Workspace, args) -> None:
    projects = [ws.find(args.project, archived=True)] if args.project else None
    if projects is None:
        try:
            projects = [ws.here()]
        except ProjError:
            projects = ws.all_projects()
    rows = [_row(p, ws.zellij) for p in projects]
    if args.json:
        print(json.dumps(rows if len(rows) != 1 else rows[0], indent=2))
        return
    for r in rows:
        print(f"{r['slug']} ({r['status']}): {r['title']}\n  {r['path']}")
        if ws.zellij.enabled:
            z = {"live": "running", "exited": "saved (proj session resurrects it)"}
            print(f"  zellij session: {z.get(r['session'], 'none (proj session starts one)')}")
        for x in r["repos"]:
            print(f"  {x['name']:<20} {x['branch']:<24} {x['state']}")
        if not r["repos"]:
            print("  (no repos)")


def cmd_check(ws: Workspace, args) -> None:
    problems = []
    listed = set()
    for p in ws.all_projects(archived=True):
        for e in p.repos:
            if not (isinstance(e, dict) and e.get("name")):
                continue
            wt = p.worktree_path(str(e["name"]))
            listed.add(str(wt.resolve()) if wt.exists() else str(wt))
            if p.archived:
                continue
            st = worktree_state(wt)
            if not st.exists:
                problems.append(f"{p.slug}/{e['name']}: worktree missing (proj sync {p.slug})")
            elif st.unsafe:
                problems.append(f"{p.slug}/{e['name']}: {st.describe()}")
    # Worktrees git knows about that no project lists.
    projects_root = str(ws.cfg.projects.resolve())
    seen_repos = set()
    if ws.cfg.repos.is_dir():
        for child in sorted(ws.cfg.repos.iterdir()):
            if not child.is_dir() or not git_ok("rev-parse", "--git-dir", cwd=child):
                continue
            cd = str(common_dir(child))
            if cd in seen_repos:
                continue
            seen_repos.add(cd)
            for line in git("worktree", "list", "--porcelain", cwd=child).splitlines():
                if not line.startswith("worktree "):
                    continue
                path = line[len("worktree "):]
                if path.startswith(projects_root + os.sep) and path not in listed:
                    if not Path(path).exists():
                        problems.append(f"{path}: stale worktree entry in {child} (git -C {child} worktree prune)")
                    else:
                        problems.append(f"{path}: worktree not listed in its project (proj sync)")
    if ws.is_repo() and git_ok("rev-parse", "--verify", "-q", "@{upstream}", cwd=ws.cfg.projects):
        ahead = git("rev-list", "--count", "@{upstream}..HEAD", cwd=ws.cfg.projects)
        if ahead != "0":
            if ws.cfg.push:
                problems.append(
                    f"{ws.cfg.projects}: {ahead} commit(s) not pushed yet (proj-push.timer pushes "
                    "every 15 min; `systemctl --user start proj-push` now; "
                    "`journalctl --user -u proj-push` if it keeps failing)"
                )
            else:
                problems.append(f"{ws.cfg.projects}: {ahead} commit(s) not pushed (git push)")
    if ws.is_repo():
        tracked = git("ls-files", "-s", cwd=ws.cfg.projects)
        for line in tracked.splitlines():
            if line.startswith("160000"):
                problems.append(f"{line.split(chr(9))[-1]}: committed as an embedded repo in {ws.cfg.projects}")
    for msg in problems:
        print(msg)
    if not problems:
        info("All worktrees are committed and pushed.")
    sys.exit(1 if problems else 0)


def cmd_clone(ws: Workspace, args) -> None:
    print(ws.clone(args.url, args.name))


def cmd_here(ws: Workspace, args) -> None:
    p = ws.here()
    print(p.path if args.path else p.slug)


def cmd_path(ws: Workspace, args) -> None:
    p = ws.find(args.project, archived=True)
    if args.repo:
        print(p.worktree_path(args.repo))
    else:
        print(p.path)


def cmd_code(ws: Workspace, args) -> None:
    p = ws.find(args.project, archived=True)
    p.write_generated()
    os.execvp("code", ["code", str(p.workspace_file)])


def cmd_session(ws: Workspace, args) -> None:
    p = ws.find(args.project)
    if args.print_layout:
        print(p.zellij_layout().read_text(), end="")
        return
    z = ws.zellij
    if not z.enabled:
        raise ProjError("zellij integration is off (zellij in proj's config), or zellij is not on PATH")
    if not args.detach and not (sys.stdin.isatty() and sys.stdout.isatty()):
        raise ProjError("attaching needs a terminal; use --detach to only start the session")
    name = p.session
    state, owner = z.state(name), z.owner(name)
    if state and owner and owner.get("project") != str(p.path):
        raise ProjError(
            f"zellij session {name} belongs to {owner['project']}; "
            f"end it with `zellij delete-session --force {name}` to start this project's"
        )
    if state == "exited" and owner and owner.get("stale"):
        z.delete(name)
        info(f"Deleted the saved zellij session {name}: it had the paths from before a rename")
        state = None
    if state is None:
        z.start(name, p.zellij_layout(), p.path)
        z.record(name, p.path)
        info(f"Started zellij session {name}")
    elif state == "exited" and (owner or args.detach or z.inside()):
        # `zellij attach` would resurrect it in the foreground, but proj's own
        # sessions first get tabs for worktrees added since it was saved.
        z.start(name, None, p.path)
        info(f"Resurrected zellij session {name}")
        if owner:
            have = set(z.tabs(name))
            for wt_name in p.names():
                wt = p.worktree_path(wt_name)
                if wt_name not in have and wt.is_dir():
                    z.action(name, "new-tab", "--name", wt_name, "--cwd", str(wt), "--no-focus")
    if state and not owner:
        warn(f"zellij session {name} wasn't started by proj; proj won't rename, delete or add tabs to it")
    if args.detach:
        print(name)
    elif z.current() == name:
        info(f"Already in zellij session {name}")
    elif z.inside():
        os.execvp("zellij", ["zellij", "action", "switch-session", name])
    else:
        os.execvp("zellij", ["zellij", "attach", name])


# --------------------------------------------------------------------------


def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(
        prog="proj",
        description="Projects in ~/projects, code in git worktrees of ~/repos.",
    )
    ap.add_argument("--no-commit", action="store_true", help="don't commit to the projects repo")
    sub = ap.add_subparsers(dest="cmd", required=True, metavar="command")

    def add(name, fn, help, aliases=()):
        sp = sub.add_parser(name, help=help, description=help, aliases=list(aliases))
        sp.set_defaults(fn=fn)
        return sp

    add("init", cmd_init, "create the projects repo and its .gitignore (idempotent)")

    sp = add("new", cmd_new, "create a project")
    sp.add_argument("slug")
    sp.add_argument("-t", "--title")
    sp.add_argument("-d", "--description", help="the brief")
    sp.add_argument("-r", "--repo", action="append", help="add a repo (repeatable)")
    sp.add_argument("--no-fetch", action="store_true")

    sp = add("add-repo", cmd_add_repo, "add a worktree of a repo to a project", aliases=["add"])
    sp.add_argument("repo", help="a directory name in ~/repos, a path, or a clone URL")
    sp.add_argument("-p", "--project", help="default: the project you are in")
    sp.add_argument("-n", "--name", help="directory name under repos/ (default: the repo's)")
    sp.add_argument("-b", "--branch", help="default: the project slug")
    sp.add_argument("--base", help="start point for a new branch (default: origin/HEAD)")
    sp.add_argument("--no-fetch", action="store_true")

    sp = add("rm-repo", cmd_rm_repo, "remove a repo's worktree from a project (keeps the branch)", aliases=["rm"])
    sp.add_argument("name")
    sp.add_argument("-p", "--project")
    sp.add_argument("-f", "--force", action="store_true", help="also when dirty or unpushed")

    sp = add(
        "done", cmd_done,
        "finish a merged change: check its branch is merged into the remote's default branch, "
        "remove its worktree (the local branch is kept) and delete the remote branch",
    )
    sp.add_argument("name", help="the worktree's name under repos/")
    sp.add_argument("-p", "--project")
    sp.add_argument("--keep-remote", action="store_true", help="don't delete the remote branch")

    sp = add("sync", cmd_sync, "make worktrees and generated files match the frontmatter")
    sp.add_argument("project", nargs="?", help="default: every project")
    sp.add_argument("--no-fetch", action="store_true")

    sp = add("archive", cmd_archive, "remove a project's worktrees and move it to archive/")
    sp.add_argument("project", nargs="?")
    sp.add_argument("-f", "--force", action="store_true")

    sp = add("unarchive", cmd_unarchive, "bring a project back from archive/ and recreate its worktrees")
    sp.add_argument("project")
    sp.add_argument("--no-fetch", action="store_true")

    sp = add("mv", cmd_mv, "rename a project, repairing its worktrees")
    sp.add_argument("old")
    sp.add_argument("new")

    sp = add("ls", cmd_ls, "list projects")
    sp.add_argument("-a", "--all", action="store_true", help="include archived")
    sp.add_argument("-s", "--status", help="only projects with this status")
    sp.add_argument("--json", action="store_true")
    sp.add_argument("--slugs", action="store_true", help="slugs only")

    sp = add("status", cmd_status, "show a project's repos and their state")
    sp.add_argument("project", nargs="?", help="default: the current project, else all")
    sp.add_argument("--json", action="store_true")

    add("check", cmd_check, "report unpushed, dirty, missing or unlisted worktrees (exit 1 if any)")

    sp = add("clone", cmd_clone, "clone a repo into ~/repos/<name>/.bare for worktrees")
    sp.add_argument("url")
    sp.add_argument("name", nargs="?")

    sp = add("here", cmd_here, "print the project containing the current directory")
    sp.add_argument("--path", action="store_true")

    sp = add("path", cmd_path, "print a project's directory, or one of its worktrees")
    sp.add_argument("project")
    sp.add_argument("repo", nargs="?")

    sp = add("code", cmd_code, "open a project's VS Code workspace")
    sp.add_argument("project", nargs="?")

    sp = add(
        "session", cmd_session,
        "attach to a project's zellij session (switch to it from inside zellij), starting it "
        "with a tab per worktree, or the project's own zellij.kdl, if it isn't running",
        aliases=["z"],
    )
    sp.add_argument("project", nargs="?")
    sp.add_argument("-d", "--detach", action="store_true", help="only start or resurrect it")
    sp.add_argument("--print-layout", action="store_true", help="print the layout a new session gets")
    return ap


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    cfg = Config.load()
    cfg.commit = not args.no_commit
    try:
        args.fn(Workspace(cfg), args)
    except ProjError as e:
        print(f"proj: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
