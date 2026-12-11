"""Exercise the packaged host wrapper against two disposable local SSH servers."""

import getpass
import os
import re
import select
import socket
import subprocess
import sys
import tempfile
import time
from contextlib import ExitStack, contextmanager
from pathlib import Path


sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "src/apprt/gtk"))
from embodied.session import Session


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


@contextmanager
def servers(root):
    target, gateway = free_port(), free_port()
    assert target != gateway
    with ExitStack() as resources:
        directory = Path(resources.enter_context(tempfile.TemporaryDirectory(dir=root)))
        for name in ["client", "host"]:
            subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "",
                            "-f", directory / name], check=True)
        key = (directory / "host.pub").read_text()
        (directory / "known").write_text(
            "".join(f"[127.0.0.1]:{port} {key}" for port in [target, gateway])
        )
        config = directory / "config"
        config.write_text(f"""Host robot jump
    Port {target}
Host gateway relay
    Port {gateway}
Host jump
    ProxyJump gateway
Host relay
    RequestTTY force
    RemoteCommand exec ssh -F {config} -t -o BatchMode=yes robot
Host *
    Hostname 127.0.0.1
    User {getpass.getuser()}
    IdentityFile {directory}/client
    IdentitiesOnly yes
    StrictHostKeyChecking yes
    UserKnownHostsFile {directory}/known
    BatchMode yes
    ConnectTimeout 5
""")
        for port in (target, gateway):
            conf = directory / f"sshd-{port}"
            conf.write_text(f"""ListenAddress 127.0.0.1
Port {port}
HostKey {directory}/host
PidFile {directory}/pid{port}
AuthorizedKeysFile {directory}/client.pub
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
UsePAM no
AllowUsers {getpass.getuser()}
Subsystem sftp internal-sftp
""")
            log = resources.enter_context((root / f"sshd-{port}.log").open("w"))
            daemon = resources.enter_context(subprocess.Popen(
                ["/usr/sbin/sshd", "-D", "-e", "-f", conf], stderr=log,
            ))
            resources.callback(daemon.terminate)
            deadline = time.monotonic() + 4
            while not (directory / f"pid{port}").exists():
                if daemon.poll() is not None or time.monotonic() > deadline:
                    raise RuntimeError(f"sshd failed, see {log.name}")
                time.sleep(0.03)
        yield config, target


def read_until(fd, pattern):
    output = b""
    deadline = time.monotonic() + 12
    while time.monotonic() < deadline:
        if select.select([fd], [], [], 0.2)[0]:
            chunk = os.read(fd, 8192)
            if not chunk:
                break
            output += chunk
            match = re.search(pattern, output)
            if match:
                return match
    raise AssertionError((pattern, output[-1024:]))


@contextmanager
def login(binary, config, alias):
    with tempfile.TemporaryDirectory(dir=config.parent) as registration:
        pid, fd = os.forkpty()
        if pid == 0:
            env = dict(os.environ, TERM="xterm-256color", GHOSTTY_SSH_SESSION_DIR=registration)
            os.execve(binary, [binary, "+ssh", "--", "-F", config, alias], env)
        try:
            report = read_until(fd, rb"ghostty-ssh-cwd://([a-f0-9]{32})@([0-9]+)\x07")
            session_id, shell_pid = (v.decode() for v in report.groups())
            record = (Path(registration) / str(pid)).read_text().split("\n")
            assert record == [alias, alias, session_id, "robot" if alias == "relay" else ""], record
            pane = Session(registration, os.readlink(f"/proc/{pid}/fd/0"))
            assert not pane.report("a" * 32 + "@" + shell_pid)
            assert not pane.report(session_id + "/wrong")
            assert pane.report(session_id + "@" + shell_pid)
            assert not pane.report(session_id + "@1")
            assert not pane.report(session_id + "/wrong\n")
            assert pane.report(session_id + "/home")
            assert pane.resolve().directory == "/home"
            yield fd, session_id, pane
            os.write(fd, b"exit\n")
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline and list(Path(registration).iterdir()):
                time.sleep(0.05)
            assert not list(Path(registration).iterdir())
        finally:
            os.close(fd)
            os.waitpid(pid, 0)


if __name__ == "__main__":
    binary, root = map(lambda p: Path(p).resolve(), sys.argv[1:])
    with servers(root) as (config, port):
        for alias in ["robot", "jump", "relay"]:
            with login(binary, config, alias) as (fd, session_id, pane):
                os.write(fd, b"""printf 'PORT=%s TERM=%s\\n' "${SSH_CONNECTION##* }" "$TERM"\n""")
                read_until(fd, f"PORT={port} TERM=xterm-256color".encode())
                assert Path(f"/tmp/embodied-ssh-{session_id}/s").is_socket()
            assert not Path(f"/tmp/embodied-ssh-{session_id}").exists()
            print(f"{alias} reached the final server, confirmed shell and cleaned up")
