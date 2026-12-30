#!/usr/bin/python3 -I
"""systemd-run, systemctl and journalctl for a container without systemd.

t3os starts the apps of each agent screen as systemd user units, and tells agents to use
`systemd-run --user -d` for work that must go on after a session. A vast.ai container has no
systemd and a read-only /sys/fs/cgroup, so this does the part of it that t3os and agents use:

  systemd-run --user [-d] [--unit=U] [--slice=S] [-E VAR[=VALUE]] [--scope|--wait|--pipe] -- command
  systemctl   --user stop|kill|status|show|is-active|list-units|restart ... [unit or pattern]
  journalctl  --user -u unit [-n N] [-f]

A runner process stands in for the cgroup of a unit: as a child subreaper it stays the ancestor
of all that the unit starts, also of daemons, so a stop reaches every one of them. There are no
memory or CPU limits, no timers, and nothing starts again after a restart of the container.

Names such as t3os-spaced or t3code are the box's own services. Supervisor runs those.
Without --user, the real programs run, if the image has them.
"""
import argparse
import ctypes
import fnmatch
import json
import os
import re
import signal
import subprocess
import sys
import time

RUN = f"{os.environ.get('XDG_RUNTIME_DIR') or f'/run/user/{os.getuid()}'}/t3os-units"
LOGS = os.path.expanduser("~/.local/state/t3os/units")
SERVICES = {"t3os-dbus", "t3os-display", "t3os-wm", "t3os-panel", "t3os-spaced", "t3os-update-agents", "t3code"}
# What belongs to one agent session, and must not follow work that outlives it.
SESSION = re.compile(r"(CLAUDE|CODEX|T3OS|T3CODE)_|(CLAUDECODE|DISPLAY|BASH_ENV|SUPERVISOR.*|PROC_NAME)$")
STOP_SECONDS = 5
KEEP_LOGS = 200


def full(unit: str) -> str:
    return unit if re.search(r"\.(service|scope|slice|timer|socket)$", unit) else unit + ".service"


def path(unit: str) -> str:
    if "/" in unit or unit.startswith("."):
        sys.exit(f"bad unit name: {unit}")
    return f"{RUN}/{unit}.json"


def start_time(pid: int) -> str:
    try:
        with open(f"/proc/{pid}/stat", errors="replace") as f:
            fields = f.read().rsplit(")", 1)[1].split()
        return "" if fields[0] == "Z" else fields[19]
    except OSError:
        return ""


def units() -> dict:
    """The live units by name. Also removes the records of runners that died."""
    found = {}
    try:
        names = os.listdir(RUN)
    except FileNotFoundError:
        return found
    for name in names:
        if not name.endswith(".json"):
            continue
        try:
            with open(f"{RUN}/{name}") as f:
                unit = json.load(f)
        except (OSError, ValueError):
            continue
        if start_time(unit["runner"]) == unit["started"]:
            found[name[:-5]] = unit
        else:
            try:
                os.remove(f"{RUN}/{name}")
            except OSError:
                pass
    return found


def match(patterns: list) -> dict:
    """The live units that a pattern names, by unit or by slice. A slice holds its child slices."""
    out = {}
    for name, unit in units().items():
        for pattern in patterns:
            pattern = full(pattern)
            if fnmatch.fnmatchcase(name, pattern) or pattern.endswith(".slice") and (
                    fnmatch.fnmatchcase(unit["slice"], pattern) or unit["slice"].startswith(pattern[:-6] + "-")):
                out[name] = unit
    return out


# ---------------------------------------------------------------- the runner


def descendants(root: int) -> list:
    children: dict = {}
    for entry in os.listdir("/proc"):
        if entry.isdigit():
            try:
                with open(f"/proc/{entry}/stat", errors="replace") as f:
                    fields = f.read().rsplit(")", 1)[1].split()
            except OSError:
                continue
            if fields[0] != "Z":
                children.setdefault(int(fields[1]), []).append(int(entry))
    found, todo = [], [root]
    while todo:
        for pid in children.get(todo.pop(), []):
            found.append(pid)
            todo.append(pid)
    return found


def signal_all(sig: int) -> bool:
    pids = descendants(os.getpid())
    for pid in pids:
        try:
            os.kill(pid, sig)
        except OSError:
            pass
    return bool(pids)


def reap(main: int) -> tuple:
    """(any child left, exit status of main or None)"""
    code = None
    while True:
        try:
            pid, status = os.waitpid(-1, os.WNOHANG)
        except ChildProcessError:
            return False, code
        if pid == 0:
            return True, code
        if pid == main:
            code = os.waitstatus_to_exitcode(status)


def runner(unit: str, args: argparse.Namespace, env: dict, ready: int) -> int:
    ctypes.CDLL(None, use_errno=True).prctl(36, 1, 0, 0, 0)  # PR_SET_CHILD_SUBREAPER
    stopping = []
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: stopping.append(1))
    try:
        child = subprocess.Popen(args.command, env=env, cwd=args.working_directory or "/", start_new_session=True,
                                 restore_signals=True)
    except OSError as error:
        os.write(ready, f"Failed to start {unit}: {error}".encode())
        return 1
    record = {"runner": os.getpid(), "started": start_time(os.getpid()), "main": child.pid, "slice": args.slice,
              "command": args.command, "description": args.description or " ".join(args.command)}
    with open(path(unit) + ".new", "w") as f:
        json.dump(record, f)
    os.replace(path(unit) + ".new", path(unit))
    os.write(ready, b"ok")
    os.close(ready)
    code, alive = None, True
    while alive and not stopping:
        alive, ended = reap(child.pid)
        code = code if ended is None else ended
        if code is not None and "ExitType=cgroup" not in args.property:
            break
        if alive and not stopping:
            time.sleep(0.5)  # a signal does not end this early (PEP 475), so a stop takes up to 0.5 s
    deadline = time.monotonic() + STOP_SECONDS
    signal_all(signal.SIGTERM)
    while time.monotonic() < deadline and descendants(os.getpid()):
        reap(child.pid)
        time.sleep(0.05)
    while signal_all(signal.SIGKILL):
        reap(child.pid)
        time.sleep(0.05)
    _, ended = reap(child.pid)
    code = ended if code is None else code
    try:
        os.remove(path(unit))
    except OSError:
        pass
    return code if code is not None and code >= 0 else 128 - (code or 0)


def daemonize(unit: str, args: argparse.Namespace, env: dict) -> None:
    """Starts the runner in the background. Returns when the command runs, exits when it cannot."""
    read, write = os.pipe()
    if os.fork() == 0:
        os.close(read)
        os.setsid()
        if os.fork():
            os._exit(0)
        code = 1
        try:
            os.chdir("/")
            null, log = os.open("/dev/null", os.O_RDONLY), os.open(f"{LOGS}/{unit}.log", os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
            os.dup2(null, 0), os.dup2(log, 1), os.dup2(log, 2)
            os.closerange(3, write), os.closerange(write + 1, 256)  # not our caller's pipes and sockets
            code = runner(unit, args, env, write)
        except BaseException as error:  # say why, because nobody sees a traceback here
            try:
                os.write(write, f"Failed to start {unit}: {error}".encode())
            except OSError:
                pass
        os._exit(code)
    os.close(write)
    os.wait()
    with os.fdopen(read) as f:
        answer = f.read()
    if answer != "ok":
        sys.exit(answer or f"Failed to start {unit}")


# ---------------------------------------------------------------- the commands


def systemd_run(argv: list) -> None:
    p = argparse.ArgumentParser(prog="systemd-run", allow_abbrev=False,
                                epilog="A small replacement: this container has no systemd.")
    p.add_argument("--user", action="store_true")
    p.add_argument("--unit", "-u")
    p.add_argument("--slice", default="app.slice")
    p.add_argument("--setenv", "-E", action="append", default=[])
    p.add_argument("--working-directory")
    p.add_argument("--same-dir", "-d", action="store_true")
    p.add_argument("--property", "-p", action="append", default=[])
    p.add_argument("--description")
    p.add_argument("--expand-environment", default="no")
    for flag in ("--scope", "--wait", "--pipe", "-P", "--pty", "-t", "--quiet", "-q", "--collect", "-G", "--no-block",
                 "--remain-after-exit", "-r", "--no-ask-password", "--slice-inherit"):
        p.add_argument(flag, action="store_true")
    p.add_argument("command", nargs=argparse.REMAINDER)
    args, unknown = p.parse_known_args(argv)
    if unknown:
        # A timer that never fires would be worse than an error.
        sys.exit(f"systemd-run: {unknown[0]} does not work here. This container has no systemd. "
                 "For a timer, use cron: `crontab -e`, or a loop with sleep.")
    if args.command[:1] == ["--"]:
        del args.command[0]
    if not args.command:
        sys.exit("systemd-run: no command")
    extra = {}
    for item in args.setenv:
        name, given, value = item.partition("=")
        if given:
            extra[name] = value
        elif name in os.environ:
            extra[name] = os.environ[name]
    if args.scope:  # runs in the foreground with the caller's environment, as in systemd
        if args.working_directory:
            os.chdir(args.working_directory)
        try:
            os.execvpe(args.command[0], args.command, {**os.environ, **extra})
        except OSError as error:
            sys.exit(f"systemd-run: {args.command[0]}: {error}")
    if args.same_dir:
        args.working_directory = os.getcwd()
    env = {k: v for k, v in os.environ.items() if not SESSION.match(k)} | extra
    if args.wait or args.pipe or args.P or args.pty or args.t:
        try:
            sys.exit(subprocess.run(args.command, env=env, cwd=args.working_directory).returncode)
        except OSError as error:
            sys.exit(f"systemd-run: {args.command[0]}: {error}")
    unit = full(args.unit or f"run-{os.urandom(6).hex()}")
    if unit in units():
        sys.exit(f"Failed to start {unit}: it runs already")
    args.slice = args.slice if args.slice.endswith(".slice") else args.slice + ".slice"
    os.makedirs(RUN, mode=0o700, exist_ok=True)
    os.makedirs(LOGS, mode=0o700, exist_ok=True)
    old = sorted((e for e in os.scandir(LOGS) if e.name[:-4] not in units()), key=lambda e: e.stat().st_mtime)
    for entry in old[:-KEEP_LOGS]:
        os.remove(entry.path)
    daemonize(unit, args, env)
    if not (args.quiet or args.q):
        print(f"Running as unit: {unit}", file=sys.stderr)


def supervisor(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run(["sudo", "-n", "supervisorctl", *args], capture_output=True, text=True)


def service_state(name: str) -> str:
    fields = supervisor("status", name).stdout.split()
    state = fields[1] if len(fields) > 1 else ""
    return {"RUNNING": "active", "STARTING": "activating", "BACKOFF": "activating", "FATAL": "failed"}.get(state, "inactive")


def stop(found: dict) -> None:
    for unit in found.values():
        try:
            os.kill(unit["runner"], signal.SIGTERM)
        except OSError:
            pass
    deadline = time.monotonic() + STOP_SECONDS + 5
    while time.monotonic() < deadline and any(start_time(u["runner"]) == u["started"] for u in found.values()):
        time.sleep(0.05)
    units()  # removes what a killed runner left


def systemctl(argv: list) -> None:
    p = argparse.ArgumentParser(prog="systemctl", allow_abbrev=False,
                                epilog="A small replacement: this container has no systemd.")
    p.add_argument("--property", "-p", action="append", default=[])
    p.add_argument("--signal", "-s", default="TERM")
    for flag in ("--user", "--value", "--quiet", "-q", "--now", "--all", "-a", "--no-legend", "--no-pager", "--plain",
                 "--full", "-l", "--no-block"):
        p.add_argument(flag, action="store_true")
    p.add_argument("verb", nargs="?", default="list-units")
    p.add_argument("units", nargs="*")
    args = p.parse_args(argv)
    verb, quiet = args.verb, args.quiet or args.q
    ours = [u.removesuffix(".service") for u in args.units if u.removesuffix(".service") in SERVICES]
    other = [u for u in args.units if u.removesuffix(".service") not in SERVICES]
    if verb in ("daemon-reload", "reset-failed", "import-environment", "set-environment", "unset-environment"):
        return
    if verb == "show-environment":
        print("\n".join(f"{k}={v}" for k, v in sorted(os.environ.items()) if not SESSION.match(k) and "\n" not in v))
    elif verb == "list-units":
        for name, unit in sorted((match(args.units) if args.units else units()).items()):
            print(f"{name} loaded active running {unit['description']}")
        for name in sorted(SERVICES) if not args.units else ours:
            print(f"{name}.service loaded {service_state(name)} supervisor")
    elif verb in ("stop", "kill"):
        found = match(other) if other else {}
        if verb == "kill" and args.signal.removeprefix("SIG") not in ("TERM", "KILL", "9", "15"):
            for unit in found.values():
                for pid in descendants(unit["runner"]):
                    try:
                        os.kill(pid, getattr(signal, "SIG" + args.signal.removeprefix("SIG")))
                    except OSError:
                        pass
        else:
            stop(found)
        for name in ours:
            print(supervisor("stop", name).stdout, end="", file=sys.stderr)
    elif verb in ("start", "restart", "try-restart", "reload", "enable"):
        if other:
            sys.exit(f"systemctl: {other[0]}: this container has no systemd. Start work with `systemd-run --user -d -E PATH`, "
                     "or add a program to /etc/supervisor/conf.d and run `sudo supervisorctl update`.")
        if verb == "enable" and not args.now:
            return
        failed = False
        for name in ours:
            done = supervisor("start" if verb == "enable" else {"try-restart": "restart", "reload": "restart"}.get(verb, verb), name)
            failed |= "ERROR" in done.stdout and "already started" not in done.stdout
            print(done.stdout, end="", file=sys.stderr)
        sys.exit(1 if failed else 0)
    elif verb in ("is-active", "is-failed", "is-enabled"):
        states = [service_state(n) for n in ours] + ["active" if match([u]) else "inactive" for u in other]
        if verb == "is-enabled":
            states = ["enabled"] * len(ours) + ["transient" if match([u]) else "not-found" for u in other]
        if not quiet:
            print("\n".join(states))
        good = {"is-active": {"active"}, "is-failed": {"failed"}, "is-enabled": {"enabled", "transient"}}[verb]
        sys.exit(0 if any(s in good for s in states) else 3)
    elif verb == "show":
        wanted = [name for item in args.property for name in item.split(",")]
        for asked in args.units:
            name = asked.removesuffix(".service")
            unit = next(iter(match([asked]).values()), None) if name not in SERVICES else None
            active = service_state(name) if name in SERVICES else "active" if unit else "inactive"
            facts = {"Id": full(asked), "ActiveState": active, "SubState": "running" if active == "active" else "dead",
                     "LoadState": "loaded" if unit or name in SERVICES else "not-found",
                     "MainPID": str(unit["main"]) if unit else "0", "Slice": unit["slice"] if unit else ""}
            for key in wanted or facts:
                print(facts.get(key, "") if args.value else f"{key}={facts.get(key, '')}")
    elif verb == "status":
        if ours or not args.units:
            print(supervisor("status", *ours).stdout, end="")
        found = match(other) if args.units else units()
        for name, unit in sorted(found.items()):
            print(f"{name}: active, main PID {unit['main']}, {unit['slice']}\n  {unit['description']}\n  log: {LOGS}/{name}.log")
        if other and not found:
            print(f"{other[0]}: not running" + (f". Log: {LOGS}/{full(other[0])}.log" if os.path.exists(f"{LOGS}/{full(other[0])}.log") else ""))
            sys.exit(3)
    else:
        sys.exit(f"systemctl: `{verb}` does not work here. This container has no systemd. Services run in supervisor: `sudo supervisorctl status`.")


def journalctl(argv: list) -> None:
    p = argparse.ArgumentParser(prog="journalctl", allow_abbrev=False,
                                epilog="A small replacement: this container has no systemd.")
    p.add_argument("--unit", "-u", "--user-unit", action="append", default=[])
    p.add_argument("--lines", "-n", nargs="?", const="10")
    p.add_argument("--output", "-o")
    p.add_argument("--since", "-S")
    for flag in ("--user", "--follow", "-f", "--no-pager", "-e", "-x", "-q", "--quiet", "-b", "-r"):
        p.add_argument(flag, action="store_true")
    args = p.parse_args(argv)
    if not args.unit:
        sys.exit(f"journalctl: name a unit with -u. All logs: {LOGS}/ and /var/log/portal/")
    files = []
    for unit in args.unit:
        name = unit.removesuffix(".service")
        file = os.path.expanduser("~/.t3/userdata/logs/serve.log") if name == "t3code" else f"/var/log/portal/{name}.log" \
            if name in SERVICES else f"{LOGS}/{os.path.basename(full(unit))}.log"
        if not os.path.exists(file):
            sys.exit(f"journalctl: no log of {unit}")
        files.append(file)
    follow = ["-f"] if args.follow or args.f else []
    sys.stdout.flush()
    os.execvp("tail", ["tail", "-q", "-n", "+1" if args.lines in (None, "all") and not follow else args.lines or "10", *follow, *files])


def main() -> None:
    name, argv = sys.argv[1], sys.argv[2:]
    head = argv[:next((i for i, a in enumerate(argv) if a == "--"), len(argv))]
    if not {"--user", "--user-unit"} & set(head) and not any(a in ("--help", "-h") for a in head[:1]):
        for folder in ("/usr/bin", "/bin"):
            if os.path.exists(f"{folder}/{name}"):
                os.execv(f"{folder}/{name}", [name, *argv])
        sys.exit(f"{name}: this container has no systemd. Services run in supervisor: `sudo supervisorctl status`.")
    {"systemd-run": systemd_run, "systemctl": systemctl, "journalctl": journalctl}[name](argv)


if __name__ == "__main__":
    main()
