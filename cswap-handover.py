#!/usr/bin/env python3
"""Hand a Claude Code session over to another claude-swap account.

The conversation continues as the same session. claude-swap links every
account's projects/ to ~/.claude, so all accounts already share transcripts;
the other account only needs to open the session:

  app            opens claude://resume?session=<id> in the Claude Switcher
                 window signed in to that account. The Claude app imports
                 the session into that window's sidebar and opens it.
  --terminal     runs `cswap run <account> -- --resume <id>` in a new
                 Terminal window.
  --remote       the same, with Remote Control on, so the session can be
                 driven from another device signed in to that account.

By default it uses the app, or --remote when nobody has touched this Mac's
keyboard or mouse for AWAY_SECONDS (you are driving it from elsewhere).

The session keeps its permission mode in Terminal. The Claude app picks the mode
itself, and never opens a session in bypassPermissions (it uses Accept edits), so
when the mode changed, the handover notification says so.

Usage:
  cswap-handover                    pick an account; this folder's newest session
  cswap-handover 2                  to account 2 (number, email or alias)
  cswap-handover 2 --session <id>   a specific session
  cswap-handover 2 --terminal       open it in Terminal instead of the app
  cswap-handover 2 --remote         open it in Terminal with Remote Control on
  cswap-handover 2 --after-turn     wait in the background until the session
                                    goes quiet (what /handover uses)

Once handed over, stop using the session in the old window or terminal: both
would write to the same conversation.
"""

from __future__ import annotations

import argparse
import glob
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import time
from pathlib import Path

HOME = Path.home()
SUPPORT = HOME / "Library" / "Application Support"
PROJECTS = HOME / ".claude" / "projects"
LOG = HOME / ".claude-swap-backup" / "handover.log"
UUID = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$", re.I)

# Claude Switcher's windows (keep in step with `profiles` in main.swift).
# data_dir None is the regular Claude app's own folder.
WINDOWS = [
    {"title": "Claude – Personal", "app": "/Applications/Claude.app", "data_dir": None},
    {"title": "Claude – The-code-1", "app": "/Applications/Claude The-code-1.app",
     "data_dir": str(SUPPORT / "Claude-Max")},
    {"title": "Claude – The-code-2", "app": "/Applications/Claude The-code-2.app",
     "data_dir": str(SUPPORT / "Claude-The-code-2")},
]

QUIET_SECONDS = 6        # --after-turn: transcript unchanged this long = turn over
QUIET_TIMEOUT = 15 * 60  # give up waiting for the turn after this
OPEN_TIMEOUT = 5 * 60    # wait this long for a closed window to be opened
AWAY_SECONDS = 5 * 60    # keyboard and mouse untouched this long = driven remotely

# Permission modes as transcripts and the app store them: (name for `claude
# --permission-mode`, name in the app's mode menu).
MODES = {
    "default": ("manual", "Manual"),
    "acceptEdits": ("acceptEdits", "Accept edits"),
    "plan": ("plan", "Plan"),
    "auto": ("auto", "Auto"),
    "dontAsk": ("dontAsk", "Don't ask"),
    "bypassPermissions": ("bypassPermissions", "Bypass permissions"),
}


class HandoverError(Exception):
    pass


# -- accounts and windows ---------------------------------------------------

def cswap() -> str:
    return shutil.which("cswap") or str(HOME / ".local" / "bin" / "cswap")


def accounts() -> list[dict]:
    out = subprocess.run([cswap(), "list", "--json"], capture_output=True, text=True)
    try:
        return json.loads(out.stdout)["accounts"]
    except (json.JSONDecodeError, KeyError) as e:
        raise HandoverError(f"couldn't read accounts from `cswap list --json`: {e}")


def resolve_account(spec: str, accts: list[dict]) -> dict:
    s = spec.strip().lower()
    for a in accts:
        names = {str(a.get("number")), str(a.get("email", "")).lower(), str(a.get("alias") or "").lower()}
        if s in names:
            return a
    matches = [a for a in accts if str(a.get("email", "")).lower().startswith(s)]
    if len(matches) == 1:
        return matches[0]
    raise HandoverError(f"no account matches {spec!r}; run `cswap list`")


def data_dir(window: dict) -> Path:
    return Path(window["data_dir"]) if window["data_dir"] else SUPPORT / "Claude"


def window_for(account: dict) -> dict:
    org = account.get("organizationUuid")
    for w in WINDOWS:
        try:
            cfg = json.loads((data_dir(w) / "config.json").read_text())
        except (OSError, json.JSONDecodeError):
            continue
        if cfg.get("lastActiveOrgUuid") == org:
            return w
    raise HandoverError(
        f"no Claude Switcher window is signed in to {account.get('email')}; "
        "sign in to it in one window, or use --terminal"
    )


def window_running(window: dict) -> bool:
    exe = window["app"] + "/Contents/MacOS/Claude"
    out = subprocess.run(["ps", "-axo", "args="], capture_output=True, text=True).stdout
    for line in out.splitlines():
        if not line.startswith(exe):
            continue
        rest = line[len(exe):]
        if rest and not rest.startswith(" "):
            continue  # a helper process
        if window["data_dir"]:
            if f"--user-data-dir={window['data_dir']}" in rest:
                return True
        elif "--user-data-dir" not in rest:
            return True
    return False


# -- sessions ---------------------------------------------------------------

def project_dir(cwd: str) -> Path:
    return PROJECTS / re.sub(r"[^A-Za-z0-9]", "-", cwd)


def newest_session(cwd: str) -> str:
    files = sorted(project_dir(cwd).glob("*.jsonl"), key=lambda p: p.stat().st_mtime, reverse=True)
    for f in files:
        if UUID.match(f.stem):
            return f.stem
    raise HandoverError(f"no Claude Code session found for {cwd}; pass --session <id>")


def transcript(session: str) -> Path:
    hits = glob.glob(str(PROJECTS / "*" / f"{session}.jsonl"))
    if not hits:
        raise HandoverError(f"no transcript for session {session} under {PROJECTS}")
    return Path(hits[0])


def session_cwd(path: Path) -> str:
    with path.open(encoding="utf-8", errors="replace") as f:
        for line in f:
            try:
                cwd = json.loads(line).get("cwd")
            except (json.JSONDecodeError, AttributeError):
                continue
            if cwd:
                return cwd
    raise HandoverError(f"can't tell which folder session {path.stem} ran in")


def session_mode(session: str) -> str | None:
    """The permission mode the session is in, or None if nothing says."""
    # /handover runs inside the session: the app names it in the environment, and that
    # window's own record has the current mode.
    ids = [os.environ.get(f"CLAUDE_CODE_{k}") for k in ("ACCOUNT_UUID", "ORGANIZATION_UUID", "HOST_SESSION_ID")]
    if all(ids):
        for w in WINDOWS:
            try:
                record = json.loads(data_dir(w).joinpath("claude-code-sessions", *ids[:2], f"{ids[2]}.json").read_text())
            except (OSError, ValueError):
                continue
            if record.get("cliSessionId") == session and record.get("permissionMode") in MODES:
                return record["permissionMode"]
    # Otherwise the last mode in the transcript. It can be another window's, as all accounts
    # share it. A session that changed folders has several, and the newest may name no mode.
    paths = [Path(p) for p in glob.glob(str(PROJECTS / "*" / f"{session}.jsonl"))]
    for path in sorted(paths, key=lambda p: p.stat().st_mtime, reverse=True):
        if mode := transcript_mode(path):
            return mode
    return None


def transcript_mode(path: Path) -> str | None:
    mode = None
    with path.open("rb") as f:
        for line in f:
            if b'"permissionMode"' not in line:
                continue
            try:
                record = json.loads(line)
            except ValueError:
                continue
            if record.get("type") in ("user", "permission-mode") and not record.get("isSidechain"):
                mode = record.get("permissionMode") or mode
    return mode if mode in MODES else None


def turn_finished(path: Path) -> bool:
    """Whether the last message is a finished assistant reply (not a tool call)."""
    with path.open("rb") as f:
        f.seek(0, os.SEEK_END)
        f.seek(max(0, f.tell() - 512 * 1024))
        lines = f.read().decode("utf-8", "replace").splitlines()
    for line in reversed(lines):
        try:
            record = json.loads(line)
        except json.JSONDecodeError:
            continue
        if record.get("type") == "assistant":
            reason = (record.get("message") or {}).get("stop_reason")
            return reason not in (None, "tool_use", "pause_turn")
        if record.get("type") == "user":
            return False
    return False


def wait_until_quiet(path: Path) -> None:
    time.sleep(3)
    deadline = time.time() + QUIET_TIMEOUT
    while time.time() < deadline:
        if time.time() - path.stat().st_mtime >= QUIET_SECONDS and turn_finished(path):
            return
        time.sleep(1)
    raise HandoverError("the session kept working for 15 minutes; hand it over once it stops")


def session_title(path: Path) -> str:
    title = None
    with path.open("rb") as f:
        f.seek(0, os.SEEK_END)
        f.seek(max(0, f.tell() - 512 * 1024))
        for line in f.read().decode("utf-8", "replace").splitlines():
            if '"custom-title"' in line or '"ai-title"' in line:
                try:
                    record = json.loads(line)
                except json.JSONDecodeError:
                    continue
                title = record.get("customTitle") or record.get("aiTitle") or title
    return (title or "Handed-over session")[:80]


def idle_seconds() -> float:
    """How long this Mac's keyboard and mouse have gone untouched."""
    out = subprocess.run(["ioreg", "-c", "IOHIDSystem", "-d", "4"], capture_output=True, text=True).stdout
    m = re.search(r'"HIDIdleTime" = (\d+)', out)
    return int(m.group(1)) / 1e9 if m else 0.0


def trusts_folder(account: dict, cwd: str) -> bool:
    """Whether the account's claude-swap profile has accepted Claude Code's folder-trust
    question for cwd. A terminal session stops at that question until someone answers it
    at this Mac, which nobody can do from another device."""
    for profile in (HOME / ".claude-swap-backup" / "sessions").glob(f"{account['number']}-*"):
        try:
            projects = json.loads((profile / ".claude.json").read_text()).get("projects") or {}
        except (OSError, json.JSONDecodeError):
            continue
        return bool((projects.get(cwd) or {}).get("hasTrustDialogAccepted"))
    return False


def away() -> bool:
    return idle_seconds() >= AWAY_SECONDS


# -- delivery ---------------------------------------------------------------

def notify(message: str, subtitle: str = "") -> None:
    script = f"display notification {applescript(message)} with title \"Claude handover\""
    if subtitle:
        script += f" subtitle {applescript(subtitle)}"
    subprocess.run(["osascript", "-e", script], capture_output=True)


def applescript(text: str) -> str:
    return '"' + text.replace("\\", "\\\\").replace('"', '\\"') + '"'


LSREGISTER = ("/System/Library/Frameworks/CoreServices.framework/Frameworks/"
              "LaunchServices.framework/Support/lsregister")


def unregister(app: str) -> None:
    """Opening a badged copy by path registers it with Launch Services, and a registered copy
    can take over `claude://` links meant for the real Claude. Claude Switcher keeps the
    copies unregistered (`unregister` in main.swift); do the same, now and once more later."""
    subprocess.run([LSREGISTER, "-u", app], capture_output=True)
    subprocess.Popen(["/bin/sh", "-c", f"sleep 5; {shlex.quote(LSREGISTER)} -u {shlex.quote(app)}"],
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)


def listed(window: dict, session: str) -> dict | None:
    """The window's own record of the session, or None if it isn't in its list. A session that
    started in that window has another id there, and names this one as its cliSessionId."""
    for f in (data_dir(window) / "claude-code-sessions").glob("*/*/local_*.json"):
        try:
            record = json.loads(f.read_text())
        except (OSError, ValueError):
            continue
        if f.stem == f"local_{session}" or record.get("cliSessionId") == session:
            return record
    return None


def mode_reminder(mode: str | None, record: dict) -> str | None:
    """What to tell the user when the window has the session in another permission mode."""
    now = record.get("permissionMode")
    if not mode or not now or now == mode:
        return None
    now_label = MODES[now][1] if now in MODES else now
    return f"It was in {MODES[mode][1]} and opened in {now_label}. Pick the mode you want in the mode menu."


def to_app(account: dict, session: str, mode: str | None, wait: bool) -> tuple[str, str | None]:
    """Returns what happened, and a reminder if the permission mode changed."""
    window = window_for(account)
    if not window_running(window):
        if not wait:
            raise HandoverError(f"open {window['title']} from Claude Switcher first, then retry")
        notify(f"Open {window['title']} from Claude Switcher to finish the handover")
        deadline = time.time() + OPEN_TIMEOUT
        while not window_running(window):
            if time.time() > deadline:
                raise HandoverError(f"{window['title']} wasn't opened within 5 minutes")
            time.sleep(2)
        time.sleep(8)  # let its main window come up
    before = listed(window, session)
    subprocess.run(["open", "-a", window["app"], f"claude://resume?session={session}"], check=True)
    if window["data_dir"]:
        unregister(window["app"])
    if before:
        return (f"opened in {window['title']} ({account['email']}), where it was already listed",
                mode_reminder(mode, before))
    for _ in range(15):
        if record := listed(window, session):
            return f"opened in {window['title']} ({account['email']})", mode_reminder(mode, record)
        time.sleep(1)
    raise HandoverError(
        f"sent the session to {window['title']}, but it didn't show up in its list; "
        "check that window for a question (folder trust, sign-in)"
    )


def to_terminal(account: dict, session: str, cwd: str, mode: str | None, remote: bool = False) -> str:
    cmd = f"cd {shlex.quote(cwd)} && {shlex.quote(cswap())} run {account['number']} -- --resume {session}"
    if mode:
        cmd += f" --permission-mode {MODES[mode][0]}"
    if remote:
        cmd += f" --remote-control {shlex.quote(session_title(transcript(session)))}"
    script = f'tell application "Terminal"\nactivate\ndo script {applescript(cmd)}\nend tell'
    subprocess.run(["osascript", "-e", script], check=True, capture_output=True)
    if remote:
        return (f"opened with Remote Control on account {account['number']} ({account['email']}): "
                "find it in that account's Claude, on any device")
    return f"opened in a new Terminal window on account {account['number']} ({account['email']})"


# -- main -------------------------------------------------------------------

def pick_account(accts: list[dict]) -> dict:
    if not sys.stdin.isatty():
        raise HandoverError("say which account, e.g. `cswap-handover 2`")
    for a in accts:
        pct = (a.get("usage") or {}).get("sevenDay", {}).get("pct")
        used = f"{pct:.0f}% of the week used" if isinstance(pct, (int, float)) else "usage unknown"
        print(f"  {a['number']}: {a['email']} ({used})")
    return resolve_account(input("Hand over to account: "), accts)


def detach(argv: list[str]) -> None:
    """Re-run this command in the background, so /handover can return at once."""
    LOG.parent.mkdir(parents=True, exist_ok=True)
    with LOG.open("a") as log:
        subprocess.Popen(
            [sys.executable, os.path.abspath(__file__), *argv],
            env={**os.environ, "CSWAP_HANDOVER_DETACHED": "1"},
            stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True,
        )


def main() -> int:
    parser = argparse.ArgumentParser(prog="cswap-handover", description=__doc__.split("\n")[0])
    parser.add_argument("account", nargs="?", help="account number, email or alias")
    parser.add_argument("--session", help="session id (default: this folder's newest)")
    parser.add_argument("--terminal", action="store_true", help="open in Terminal, not the app")
    parser.add_argument("--remote", action="store_true",
                        help="open in Terminal with Remote Control on (default when away from this Mac)")
    parser.add_argument("--after-turn", action="store_true",
                        help="wait in the background until the session goes quiet")
    args = parser.parse_args()
    background = os.environ.get("CSWAP_HANDOVER_DETACHED") == "1"

    try:
        accts = accounts()
        account = resolve_account(args.account, accts) if args.account else pick_account(accts)
        session = args.session if args.session is not None else newest_session(os.getcwd())
        if not UUID.match(session):
            raise HandoverError(f"{session!r} isn't a session id (from /handover: the skill "
                                "didn't receive this session's id)")
        path = transcript(session)
        cwd = session_cwd(path)
        remote = args.remote or (not args.terminal and away())
        if remote and not trusts_folder(account, cwd):
            raise HandoverError(
                f"account {account['number']} hasn't trusted {cwd} yet, so the session would stop at "
                "Claude Code's trust question on this Mac. Answer it once here: run "
                f"`cswap run {account['number']}` in that folder and choose to trust it")
        if not (args.terminal or remote):
            window_for(account)  # fail now, not in the background

        if args.after_turn and not background:
            detach([str(account["number"]), "--session", session, "--after-turn",
                    *(["--terminal"] if args.terminal else []), *(["--remote"] if args.remote else [])])
            print(f"Handing session {session} over to account {account['number']} ({account['email']}) "
                  f"once this turn ends. Log: {LOG}")
            return 0

        if args.after_turn:
            wait_until_quiet(path)
        mode = session_mode(session)  # read before the session continues elsewhere
        reminder = None
        if args.terminal or args.remote:
            result = to_terminal(account, session, cwd, mode, remote=args.remote)
        elif away():
            result = to_terminal(account, session, cwd, mode, remote=True)
        else:
            result, reminder = to_app(account, session, mode, wait=background)
        print(f"{time.strftime('%Y-%m-%d %H:%M:%S')} handover {session}: {result}"
              + (f". {reminder}" if reminder else ""))
        if background and reminder:
            notify(reminder, subtitle=f"Session {result}")
        elif background:
            notify(f"Session {result}")
        return 0
    except (HandoverError, subprocess.CalledProcessError) as e:
        print(f"{time.strftime('%Y-%m-%d %H:%M:%S')} handover failed: {e}", file=sys.stderr)
        if background:
            notify(f"Handover failed: {e}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
