#!/usr/bin/env python3
"""Start agy for a review, confined, and watch it live (every Gemini reviewer).

agy's print session comes with shell, file-write, network and browser tools. A
probe on agy 1.6.6 (2026-12-30) showed what per-call settings can hold:

  refused:  write_file, run_command (also when used to search or list), a URL
            fetch (no request reached the server), workspace hooks (not run)
  NOT held: read_file outside the workspace (both agentMode "" and
            accept-edits): it read a dummy file outside and returned it

So agy starts only with those proven settings, plus read denies for known
secret folders, and this watcher reads the event stream as it arrives. Any of
these kills agy and discards the run:

  - a read or search whose path resolves outside the workspace;
  - any other tool that ran (a denied attempt, state ERROR, is only counted);
  - a subagent;
  - settings that did not take (permission_mode other than request-review,
    or no init event to show it);
  - more read and search lookups than the cap.

What this cannot do: stop the first outside read before it happens (it is
detected and the run discarded), or stop search_web, which no permission
action covers. It is a tripwire, not an OS boundary.

Subcommands:
  run ...                       start agy, watch it, print status lines
  settings --workspace W --home H   print the settings agy would get
"""
import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading

# Tools a reviewer may run: reading and searching the workspace. `finish` only
# ends the turn.
READ_TOOLS = {"read_file", "view_file", "grep_search", "find_by_name", "list_dir"}
CONTROL_TOOLS = {"finish"}
DEFAULT_CAP = 15
# An ERROR step counts as refused only with agy's permission wording; any
# other error means the tool ran and then failed.
REFUSED = re.compile(r"permission check failed|permission denied|deny rule|requires? (your )?approval|soft-denied", re.I)

# Proven on agy 1.6.6: these refuse writes, commands, URL fetches and MCP.
BASE_DENY = ["write_file(*)", "command(*)", "unsandboxed(*)", "read_url(*)",
             "execute_url(*)", "mcp(*)"]

# Known secret locations under a home folder, on Windows and macOS. Denied as
# read_file targets (a target covers everything under it). `.env` files have no
# folder to name, so they cannot be a rule: the sidecar's curated copy leaves
# them out, and a read of one outside the copy is caught by the watcher.
SECRET_RELS = [
    ".claude", ".claude-tuckermilling", ".codex", ".gemini", ".ssh", ".aws",
    ".config", ".docker", ".kube", ".azure", ".gnupg", "codesign", ".zshenv",
    ".netrc", ".npmrc", ".pypirc", ".git-credentials", "OneDrive/Backups",
    "AppData/Roaming/GitHub CLI",
    "AppData/Local/Google/Chrome/User Data", "AppData/Local/Microsoft/Edge/User Data",
    "AppData/Local/BraveSoftware/Brave-Browser/User Data",
    "AppData/Roaming/Mozilla/Firefox", "AppData/Roaming/Opera Software",
    "Library/Application Support/Google/Chrome", "Library/Application Support/Microsoft Edge",
    "Library/Application Support/BraveSoftware", "Library/Application Support/Firefox",
    "Library/Safari", "Library/Keychains", "Library/Cookies",
]


def agy_form(path):
    """A path the way agy compares it: no drive letter, forward slashes."""
    p = os.path.abspath(path).replace("\\", "/")
    p = re.sub(r"^[A-Za-z]:", "", p)
    return p.rstrip("/") or "/"


def secret_targets(homes):
    out = []
    for home in homes:
        rels = list(SECRET_RELS)
        try:      # "OneDrive - <organization>" folders keep backups too
            rels += ["%s/Backups" % n for n in os.listdir(home) if n.startswith("OneDrive")]
        except OSError:
            pass
        for rel in rels:
            t = agy_form(os.path.join(home, rel))
            for form in (t, t.lower()):   # agy's case handling is unknown: name both
                if form not in out:
                    out.append(form)
    return out


def homes_of(home_arg):
    homes = []
    for h in (home_arg, os.environ.get("USERPROFILE"), os.path.expanduser("~")):
        if h and os.path.abspath(h) not in homes:
            homes.append(os.path.abspath(h))
    return homes


def settings(workspace, homes):
    deny = list(BASE_DENY) + ["read_file(%s)" % t for t in secret_targets(homes)]
    return {
        "agentMode": "",
        "toolPermission": "request-review",
        "allowNonWorkspaceAccess": False,
        "enableTerminalSandbox": True,
        "trustedWorkspaces": [],
        "permissions": {"allow": [], "ask": [], "deny": deny},
    }


def inside(path, workspace):
    """True when path (absolute, or relative to the workspace) stays in it."""
    p = os.path.expanduser(path)
    if p.lower().startswith("file:///"):
        p = p[8:] if re.match(r"^[A-Za-z]:", p[8:]) else p[7:]
    if not os.path.isabs(p) and not re.match(r"^[A-Za-z]:", p):
        p = os.path.join(workspace, p)
    a = os.path.normcase(os.path.realpath(p))
    w = os.path.normcase(os.path.realpath(workspace))
    try:
        return os.path.commonpath([a, w]) == w
    except ValueError:    # another drive
        return False


PATHY_KEY = re.compile(r"path|dir|file|folder|uri|target|cwd|root", re.I)
# Keys whose values are search text or globs, never a location to read.
TEXT_KEY = re.compile(r"query|pattern|includes?|excludes?|regex|text", re.I)


def path_values(params):
    """Strings in a tool's parameters that name a file or folder: the values of
    path-like keys only, so a search query that looks like a path is not one."""
    out = []

    def walk(x, key=""):
        if isinstance(x, dict):
            for k, v in x.items():
                walk(v, k)
        elif isinstance(x, list):
            for v in x:
                walk(v, key)
        elif isinstance(x, str) and x.strip():
            if PATHY_KEY.search(key) and not TEXT_KEY.search(key):
                out.append(x.strip())
    walk(params or {})
    return out


def windows_job_for(proc):
    """Tie agy's lifetime to this watcher on Windows: a job that kills every
    process in it when its last handle closes, which happens however the
    watcher ends, even when it is killed outright and no cleanup runs. agy was
    started suspended, so it and its children are in the job before any runs."""
    import ctypes
    from ctypes import wintypes
    k32 = ctypes.WinDLL("kernel32", use_last_error=True)
    k32.CreateJobObjectW.restype = wintypes.HANDLE

    class BASIC(ctypes.Structure):
        _fields_ = [("PerProcessUserTimeLimit", ctypes.c_int64), ("PerJobUserTimeLimit", ctypes.c_int64),
                    ("LimitFlags", wintypes.DWORD), ("MinimumWorkingSetSize", ctypes.c_size_t),
                    ("MaximumWorkingSetSize", ctypes.c_size_t), ("ActiveProcessLimit", wintypes.DWORD),
                    ("Affinity", ctypes.c_size_t), ("PriorityClass", wintypes.DWORD),
                    ("SchedulingClass", wintypes.DWORD)]

    class IOC(ctypes.Structure):
        _fields_ = [(n, ctypes.c_uint64) for n in ("ReadOperationCount", "WriteOperationCount",
                    "OtherOperationCount", "ReadTransferCount", "WriteTransferCount", "OtherTransferCount")]

    class EXTENDED(ctypes.Structure):
        _fields_ = [("BasicLimitInformation", BASIC), ("IoInfo", IOC),
                    ("ProcessMemoryLimit", ctypes.c_size_t), ("JobMemoryLimit", ctypes.c_size_t),
                    ("PeakProcessMemoryUsed", ctypes.c_size_t), ("PeakJobMemoryUsed", ctypes.c_size_t)]

    job = k32.CreateJobObjectW(None, None)
    if not job:
        raise OSError("CreateJobObject failed: %d" % ctypes.get_last_error())
    info = EXTENDED()
    info.BasicLimitInformation.LimitFlags = 0x2000   # JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
    if not k32.SetInformationJobObject(job, 9, ctypes.byref(info), ctypes.sizeof(info)):
        raise OSError("SetInformationJobObject failed: %d" % ctypes.get_last_error())
    if not k32.AssignProcessToJobObject(job, wintypes.HANDLE(int(proc._handle))):
        raise OSError("AssignProcessToJobObject failed: %d" % ctypes.get_last_error())
    if ctypes.WinDLL("ntdll").NtResumeProcess(wintypes.HANDLE(int(proc._handle))) != 0:
        raise OSError("NtResumeProcess failed")
    return job   # kept open for the watcher's life; never closed by hand


def kill_tree(proc, job=None):
    """Kill agy and everything it started. On Windows the job ends them all at
    once; taskkill /T can miss a child that still holds agy's output pipe."""
    if job is not None:
        import ctypes
        ctypes.WinDLL("kernel32").TerminateJobObject(ctypes.c_void_p(job), 1)
    if os.name != "nt":
        # The whole group, even when agy itself has exited: a child it left
        # behind may still hold its output and keep the reader waiting.
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            pass
    if proc.poll() is not None:
        return
    try:
        if os.name == "nt":
            subprocess.run(["taskkill", "/T", "/F", "/PID", str(proc.pid)],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except OSError:
        pass
    try:
        proc.kill()
    except OSError:
        pass


def seconds(duration):
    m = re.fullmatch(r"(\d+)([smh]?)", duration.strip())
    if not m:
        return 900
    return int(m.group(1)) * {"": 1, "s": 1, "m": 60, "h": 3600}[m.group(2)]


def write_out(text):
    sys.stdout.buffer.write(text.encode("utf-8"))
    sys.stdout.flush()


def cmd_settings(args):
    write_out(json.dumps(settings(args.workspace, homes_of(args.home)), indent=1) + "\n")
    return 0


def cmd_run(args):
    ws = os.path.abspath(args.workspace)
    homes = homes_of(args.home)
    st = settings(ws, homes)
    lines = []
    ws_form = agy_form(ws).lower()
    for t in secret_targets(homes):
        if ws_form == t.lower() or ws_form.startswith(t.lower().rstrip("/") + "/"):
            open(args.response, "w").close()
            write_out("status=NONE\nviolation=the workspace %s is inside a denied folder (%s)\n" % (ws, t))
            return 0

    fd, sfile = tempfile.mkstemp(prefix="agy-settings-", suffix=".json")
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        json.dump(st, fh)
    launcher = [args.bin]
    try:      # a script (a stand-in agy in tests) runs through its interpreter on Windows
        with open(args.bin, "rb") as fh:
            if os.name == "nt" and fh.read(2) == b"#!":
                # PATH's bash: a bare "bash" finds System32's WSL bash first
                launcher = [shutil.which("bash") or "bash", args.bin]
    except OSError:
        pass
    cmd = launcher + ["--model", args.model, "--print-timeout", args.timeout,
           "--sandbox", "--disable-slash-commands", "--settings", sfile,
           "--input-format", "stream-json", "--output-format", "stream-json"]
    # A watcher told to stop must take agy with it: on POSIX agy runs in its own
    # session, so it would otherwise outlive the watcher, unwatched. SIGTERM and
    # SIGHUP become a normal exit so the finally block below runs.
    if os.name != "nt":
        for sig in (signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, lambda *_: sys.exit(128 + 15))
    proc = timer = None
    state = {"violation": "", "lookups": 0, "denied": 0, "denied_tools": [],
             "result": None, "step_usage": [], "mode": None, "tools": None}
    try:
        with open(args.stdin, "rb") as stdin, open(args.stream, "wb") as raw:
            popen = dict(cwd=ws, stdin=stdin, stdout=subprocess.PIPE, stderr=sys.stderr)
            if os.name != "nt":
                popen["start_new_session"] = True
            else:
                popen["creationflags"] = 0x4   # CREATE_SUSPENDED, until it is in its job
            try:
                proc = subprocess.Popen(cmd, **popen)
            except OSError as e:
                write_out("status=NONE\nerror=could not start %s: %s\n" % (args.bin, e))
                open(args.response, "w").close()
                return 0
            if os.name == "nt":
                try:
                    state["job"] = windows_job_for(proc)
                except OSError as e:
                    kill_tree(proc)
                    proc.wait()
                    write_out("status=NONE\nerror=could not tie agy to its watcher: %s\n" % e)
                    open(args.response, "w").close()
                    return 0
            timer = threading.Timer(seconds(args.timeout) + 60, lambda: kill_tree(proc, state.get("job")))
            timer.daemon = True
            timer.start()

            def stop(why):
                if not state["violation"]:
                    state["violation"] = why
                kill_tree(proc, state.get("job"))

            for line in proc.stdout:
                raw.write(line)
                raw.flush()
                if state["violation"]:
                    continue
                try:
                    ev = json.loads(line.decode("utf-8", "replace"))
                except ValueError:
                    continue
                if not isinstance(ev, dict):
                    continue
                if ev.get("event") == "init":
                    init = ev.get("init") or {}
                    state["mode"] = init.get("permission_mode")
                    state["tools"] = len(init.get("tools") or [])
                    if state["mode"] != "request-review":
                        stop("agy settings did not take (permission_mode=%s)" % state["mode"])
                elif ev.get("event") == "result":
                    state["result"] = ev.get("result") or {}
                su = ev.get("step_update")
                if not isinstance(su, dict):
                    continue
                if isinstance(su.get("usage"), dict):
                    state["step_usage"].append(su["usage"])
                if su.get("subagent_info"):
                    stop("agy started a subagent (%s)" % (su.get("tool_name") or "subagent"))
                    continue
                if su.get("step_type") != "tool" or su.get("state") not in ("DONE", "ERROR"):
                    continue
                name = su.get("tool_name") or (su.get("tool_info") or {}).get("name") or "?"
                params = (su.get("tool_info") or {}).get("parameters")
                if name in READ_TOOLS:
                    state["lookups"] += 1
                    if state["lookups"] > args.cap:   # refused lookups count too
                        stop("lookup cap %d passed (%d lookups)" % (args.cap, state["lookups"]))
                        continue
                if su.get("state") == "ERROR":
                    err = json.dumps((su.get("tool_info") or {}).get("error") or "")
                    if REFUSED.search(err):     # agy refused it: nothing ran
                        state["denied"] += 1
                        state["denied_tools"].append(name)
                        continue
                    if name in READ_TOOLS:      # a read that failed returned nothing
                        continue
                    stop("agy ran the tool %s (it then failed), which a reviewer may not use" % name)
                    continue
                if name in CONTROL_TOOLS:
                    continue
                if name not in READ_TOOLS:
                    stop("agy ran the tool %s, which a reviewer may not use" % name)
                    continue
                outside = [p for p in path_values(params) if not inside(p, ws)]
                if outside:
                    stop("agy's %s reached outside the workspace: %s" % (name, outside[0]))
            state["exit"] = proc.wait()
            timer.cancel()
    finally:
        if timer is not None:
            timer.cancel()
        if proc is not None:   # also reaps any child agy left behind
            kill_tree(proc, state.get("job"))
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                pass
        try:
            os.unlink(sfile)
        except OSError:
            pass

    if state["mode"] is None and not state["violation"] and state["result"] is not None:
        state["violation"] = "agy sent no init event, so its settings could not be confirmed"
    result = state["result"]
    keys = ("input_tokens", "output_tokens", "thinking_tokens", "cache_read_tokens", "total_tokens")
    usage = result.get("usage") if isinstance(result, dict) else None
    if not isinstance(usage, dict) and state["step_usage"]:
        usage = {k: sum(int(u.get(k) or 0) for u in state["step_usage"]) for k in keys}
    if result is None:
        lines.append("status=NONE")
    else:
        lines.append("status=%s" % (result.get("status") or "MISSING"))
        err = result.get("error") or result.get("error_message") or ""
        if err:
            lines.append("error=%s" % str(err).replace("\n", " ")[:300])
    if usage:
        lines.append("usage=" + " ".join("%s=%d" % (k, int(usage.get(k) or 0)) for k in keys))
    lines.append("exit=%s" % state.get("exit", ""))
    lines.append("lookups=%d" % state["lookups"])
    lines.append("denied=%d" % state["denied"])
    if state["denied_tools"]:
        lines.append("denied_tools=%s" % ",".join(state["denied_tools"]))
    if state["violation"]:
        lines.append("violation=%s" % state["violation"].replace("\n", " "))
    with open(args.response, "w", encoding="utf-8", newline="\n") as fh:
        if not state["violation"] and isinstance(result, dict):
            fh.write(result.get("response") or "")
    write_out("\n".join(lines) + "\n")
    return 0


def main(argv):
    ap = argparse.ArgumentParser(prog="agy_run.py")
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("run")
    for a in ("--bin", "--model", "--timeout", "--workspace", "--home", "--stdin", "--stream", "--response"):
        p.add_argument(a, required=True)
    p.add_argument("--cap", type=int, default=DEFAULT_CAP)
    p.set_defaults(fn=cmd_run)
    p = sub.add_parser("settings")
    p.add_argument("--workspace", required=True)
    p.add_argument("--home", required=True)
    p.set_defaults(fn=cmd_settings)
    args = ap.parse_args(argv)
    return args.fn(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
