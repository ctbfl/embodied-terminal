"""Exercise the packaged host wrapper against two disposable local SSH servers."""

import getpass
import os
import re
import select
import socket
import shlex
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
from pathlib import Path


CHUNK = 16 * 32768


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


@contextmanager
def servers(root, sftp=True):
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
{"Subsystem sftp internal-sftp" if sftp else ""}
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
            def pane(*args):
                return subprocess.check_output(
                    [probe, registration, os.readlink(f"/proc/{pid}/fd/0"), session_id, shell_pid, *args],
                    text=True, timeout=30)
            yield fd, session_id, pane
            os.write(fd, b"exit\n")
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline and list(Path(registration).iterdir()):
                time.sleep(0.05)
            assert not list(Path(registration).iterdir())
        finally:
            os.close(fd)
            os.waitpid(pid, 0)


def transfers(fd, session, directory):
    source = directory / "日志 [example] 1.txt"
    data = os.urandom(CHUNK + 17)
    source.write_bytes(data)
    remote = directory / "remote"
    remote.mkdir()
    (remote / ".hidden").mkdir()
    (remote / "link").symlink_to(remote / ".hidden")
    (remote / source.name).write_bytes(b"original")
    os.write(fd, f"cd {shlex.quote(str(remote))} && echo DIR-$PWD\n".encode())
    read_until(fd, re.escape(f"DIR-{remote}".encode()))

    session("cancel", remote, source)
    assert not list(remote.glob(".embodied-*"))
    destination = Path(session("upload", remote, source))
    assert destination.name == f"{source.stem} 2.txt", destination
    assert destination.read_bytes() == data
    assert (remote / source.name).read_bytes() == b"original"

    def simultaneous_upload(_):
        return Path(session("upload", remote, source))

    with ThreadPoolExecutor(2) as pool:
        paths = list(pool.map(simultaneous_upload, range(2)))
    assert {p.name for p in paths} == {f"{source.stem} {i}.txt" for i in (3, 4)}
    assert all(p.read_bytes() == data for p in paths)
    assert not list(remote.glob(".embodied-*"))

    session("read", remote, destination)
    assert (remote / "saved.txt").read_bytes() == data

    video = remote / "large.mp4"
    with video.open("wb") as file:
        file.seek(104 * 1024 * 1024)
        file.write(b"end")
    session("video", remote, video)

    # A different foreground job may be an interactive SSH session nested
    # in the remote shell. Never preview against the previous directory.
    os.write(fd, b"echo START-$$; sleep 1; echo DONE-$$\n")
    read_until(fd, rb"START-[0-9]+")
    session("busy")
    read_until(fd, rb"DONE-[0-9]+")
    print("Verified remote cwd, completion, cancellation, rename, bytes, seek and cache")


if __name__ == "__main__":
    binary, root = map(lambda p: Path(p).resolve(), sys.argv[1:])
    probe = root / "ssh-test"
    flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", "gio-unix-2.0"], text=True)
    subprocess.run(["cc", "-Wall", "-Wextra", "-Werror", "-o", probe,
                    Path(__file__).with_suffix(".c"), *shlex.split(flags)], check=True)
    with servers(root) as (config, port):
        for alias in ["robot", "jump", "relay"]:
            with login(binary, config, alias) as (fd, session_id, pane):
                os.write(fd, b"""printf 'PORT=%s TERM=%s\\n' "${SSH_CONNECTION##* }" "$TERM"\n""")
                read_until(fd, f"PORT={port} TERM=xterm-256color".encode())
                with tempfile.TemporaryDirectory(dir=config.parent) as folder:
                    transfers(fd, pane, Path(folder))
                socket_path = Path(f"/tmp/embodied-ssh-{session_id}/s")
                assert socket_path.is_socket()
                moved = socket_path.with_name("unavailable")
                socket_path.rename(moved)
                try:
                    pane("unavailable")
                finally:
                    moved.rename(socket_path)

            assert not Path(f"/tmp/embodied-ssh-{session_id}").exists()
            print(f"{alias} reached the final server, confirmed shell and cleaned up")
    with servers(root, sftp=False) as (config, _):
        with login(binary, config, "robot") as (_, _, pane):
            pane("unavailable")
        print("Missing SFTP subsystem rejected")
