"""Match a host-side SSH registration to the job on this pane's PTY."""

import os
import re
import subprocess
import time
from dataclasses import dataclass
from pathlib import Path

HOST = ["flatpak-spawn", "--host"] if Path("/.flatpak-info").exists() else []
DESTINATION = re.compile(r"[a-zA-Z0-9][\w.-]*(?:@[a-zA-Z0-9][\w.-]*)?", re.ASCII)
SHELLS = {"ash", "bash", "csh", "dash", "elvish", "fish", "ksh", "nu", "pwsh", "sh", "tcsh", "zsh"}


class Unconfirmed(Exception):
    def __init__(self):
        super().__init__("SSH destination could not be confirmed. Open a new pane with the final host’s SSH alias.")


def valid_path(value):
    return bool(value) and len(value.encode()) <= 4096 and value.isprintable()


@dataclass(frozen=True)
class Target:
    alias: str
    session: str
    relay: str
    pid: int
    directory: str | None

    @property
    def name(self):
        return self.relay or self.alias

    def command(self):
        # ProxyCommand=false prevents OpenSSH silently opening a fresh
        # connection to another backend if either master disappears.
        options = ["-T", "-F", "/dev/null", "-o", "BatchMode=yes",
                   "-o", "StrictHostKeyChecking=yes", "-o", "ClearAllForwardings=yes",
                   "-o", "ConnectTimeout=8", "-o", "ServerAliveInterval=5",
                   "-o", "ServerAliveCountMax=2", "-o", "ControlMaster=no",
                   "-o", "ProxyCommand=false"]
        base = f"/tmp/embodied-ssh-{self.session}"
        command = [*HOST, "/usr/bin/ssh", *options, "-S", base + "/s"]
        if not self.relay:
            return [*command, "-s", "--", self.alias, "sftp"]
        # Only validated registration fields are used in this fixed command.
        inner = ["exec", "ssh", *options, "-S", base + "-relay/s", "-s", "--", self.relay, "sftp"]
        return [*command, "--", self.alias, " ".join(inner)]


class Session:
    def __init__(self, directory, tty):
        self.directory = Path(directory) if directory else None
        self.tty = tty
        self.session_id = self.pid = self.cwd = None

    def registrations(self):
        if not self.directory:
            return
        for path in self.directory.iterdir():
            if not path.name.isdecimal():
                continue
            try:
                info = path.lstat()
                if not path.is_file() or path.is_symlink() or info.st_uid != os.getuid() or info.st_size > 1024:
                    raise Unconfirmed()
                data = path.read_text().split("\n")
            except FileNotFoundError:
                continue  # The wrapper exited during enumeration.
            yield int(path.name), info.st_mtime, data

    def report(self, text):
        sid, rest = text[:32], text[32:]
        if not re.fullmatch("[0-9a-f]{32}", sid):
            return False
        if not any(len(data) == 4 and data[2] == sid for _, _, data in self.registrations()):
            return False
        if re.fullmatch(r"@[0-9]{1,10}", rest) and 1 < int(rest[1:]) <= 0xffffffff:
            if self.session_id != sid:
                self.session_id, self.pid, self.cwd = sid, int(rest[1:]), None
            return self.pid == int(rest[1:])
        if self.session_id == sid and rest.startswith("/") and valid_path(rest):
            self.cwd = rest
            return True
        return False

    def resolve(self, need_cwd=False):
        """Return a Target or a local CWD. Fail closed for unmanaged SSH."""
        if not self.tty.startswith("/dev/pts/"):
            raise Unconfirmed()
        ps = subprocess.run([*HOST, "/usr/bin/ps", "-t", self.tty, "-o",
                             "pid=,pgid=,tpgid=,euid=,etimes=,comm="],
                            capture_output=True, text=True, timeout=5, check=True)
        now = time.time()
        jobs = {}
        for line in ps.stdout.splitlines():
            pid, pg, fg, uid, age, name = line.split(maxsplit=5)
            if pg == fg and int(uid) == os.getuid() and int(pg) > 0:
                jobs[int(pid)] = (name, now - int(age) - 2)
        if not jobs:
            raise Unconfirmed()
        active = [data for pid, stamp, data in self.registrations()
                  if pid in jobs and stamp >= jobs[pid][1]]
        if active:
            if len(active) != 1 or len(active[0]) != 4:
                raise Unconfirmed()
            _, alias, sid, relay = active[0]
            if (sid != self.session_id or not self.pid or not DESTINATION.fullmatch(alias)
                    or (relay and not DESTINATION.fullmatch(relay))):
                raise Unconfirmed()
            return Target(alias, sid, relay, self.pid, self.cwd)
        if any(name in ("ssh", "ghostty", "mosh-client") for name, _ in jobs.values()):
            raise Unconfirmed()
        if need_cwd and len(jobs) == 1:
            pid, (name, _) = next(iter(jobs.items()))
            if name in SHELLS:
                cwd = subprocess.check_output([*HOST, "/usr/bin/readlink", f"/proc/{pid}/cwd"],
                                              text=True, timeout=5).removesuffix("\n")
                if cwd.startswith("/") and valid_path(cwd):
                    return cwd
        return None

    def check(self, target):
        current = self.resolve()
        if not isinstance(current, Target) or current.session != target.session:
            raise Unconfirmed()
