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
from threading import Event
from contextlib import ExitStack, contextmanager
from pathlib import Path


sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "src/apprt/gtk"))
from embodied.session import Session, Unconfirmed
from embodied.sftp import CHUNK, SFTP, open_remote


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


def unavailable(session):
    try:
        with SFTP(session, session.resolve()):
            raise AssertionError("Opened an unexpected file transfer connection")
    except ConnectionError:
        pass


def transfers(fd, session, directory):
    target = session.resolve()
    stop = Event()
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

    with SFTP(session, target, stop) as channel:
        cwd = channel.cwd()
        assert cwd == str(remote), cwd
        assert channel.complete("", cwd) == ["link/"]
        assert channel.complete(".", cwd) == [".hidden/"]
        try:
            channel.upload(source, cwd, lambda *_: stop.set())
        except InterruptedError:
            stop.clear()
        else:
            raise AssertionError("Upload did not stop")
        assert not list(remote.glob(".embodied-*"))
        destination = Path(channel.upload(source, cwd, lambda *_: None))
        assert destination.name == f"{source.stem} 2.txt"
        assert destination.read_bytes() == data
        assert (remote / source.name).read_bytes() == b"original"

    def simultaneous_upload(_):
        with SFTP(session, target) as channel:
            return Path(channel.upload(source, cwd, lambda *_: None))

    with ThreadPoolExecutor(2) as pool:
        paths = list(pool.map(simultaneous_upload, range(2)))
    assert {p.name for p in paths} == {f"{source.stem} {i}.txt" for i in (3, 4)}
    assert all(p.read_bytes() == data for p in paths)
    assert not list(remote.glob(".embodied-*"))

    with open_remote(session, target, destination.name, stop) as stream:
        assert stream.read(CHUNK - 12, 100) == data[CHUNK - 12:]
        assert stream.read(0, len(data)) == data
        destination.rename(remote / "moved.txt")
        destination.write_bytes(b"replacement")
        with (remote / "saved.txt").open("xb") as output:
            stream.copy(output)
        assert (remote / "saved.txt").read_bytes() == data

    video = remote / "large.mp4"
    with video.open("wb") as file:
        file.seek(104 * 1024 * 1024)
        file.write(b"end")
    with open_remote(session, target, str(video), stop) as stream:
        video.rename(remote / "moved")
        assert stream.read(stream.size - 3, 5) == b"end"
        for block in range(17):
            assert stream.read(block * CHUNK, 1) == b"\0"
        assert len(stream.cache) == 16
        stop.set()
        try:
            stream.read(0, 1)
        except InterruptedError:
            stop.clear()
        else:
            raise AssertionError("Cancelled video read succeeded")

    # A different foreground job may be an interactive SSH session nested
    # in the remote shell. Never preview against the previous directory.
    os.write(fd, b"echo START-$$; sleep 1; echo DONE-$$\n")
    read_until(fd, rb"START-[0-9]+")
    try:
        with open_remote(session, target, destination.name, stop):
            raise AssertionError("Automatic preview opened behind a foreground job")
    except Unconfirmed:
        pass
    read_until(fd, rb"DONE-[0-9]+")
    print("Verified remote cwd, completion, cancellation, rename, bytes, seek and cache")


if __name__ == "__main__":
    binary, root = map(lambda p: Path(p).resolve(), sys.argv[1:])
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
                    unavailable(pane)
                finally:
                    moved.rename(socket_path)

            assert not Path(f"/tmp/embodied-ssh-{session_id}").exists()
            print(f"{alias} reached the final server, confirmed shell and cleaned up")
    with servers(root, sftp=False) as (config, _):
        with login(binary, config, "robot") as (_, _, pane):
            unavailable(pane)
        print("Missing SFTP subsystem rejected")
