"""SFTP v3 over the managed session's existing OpenSSH transport."""

import os
import posixpath
import secrets
import select
import stat
import struct
import subprocess
import time
from collections import OrderedDict
from contextlib import contextmanager
from threading import Event, Lock

from .session import Unconfirmed, valid_path

INIT, VERSION, OPEN, CLOSE, READ, WRITE, LSTAT, FSTAT = range(1, 9)
OPENDIR, READDIR, REMOVE = 11, 12, 13
REALPATH, STAT, RENAME, READLINK = 16, 17, 18, 19
STATUS, HANDLE, DATA, NAME, ATTRS = range(101, 106)
BLOCK = 32 * 1024
CHUNK = 16 * BLOCK


class Status(OSError):
    def __init__(self, code, message):
        self.code = code
        super().__init__(f"SFTP {code} — {message}")


def u32(number):
    return struct.pack(">I", number)


def string(value):
    if isinstance(value, str):
        if not valid_path(value):
            raise ValueError("Invalid remote path")
        value = value.encode()
    return u32(len(value)) + value


class Packet:
    def __init__(self, raw):
        self.raw = memoryview(raw)

    def take(self, length):
        if len(self.raw) < length:
            raise ValueError("Truncated SFTP response")
        value, self.raw = self.raw[:length], self.raw[length:]
        return value

    def number(self, size=4):
        return int.from_bytes(self.take(size))

    def blob(self):
        return bytes(self.take(self.number()))

    def attrs(self):
        flags = self.number()
        size = self.number(8) if flags & 1 else None
        if flags & 2:
            self.take(8)
        mode = self.number() if flags & 4 else 0
        if flags & 8:
            self.take(8)
        if flags & 0x80000000:
            for _ in range(self.number()):
                self.blob()
                self.blob()
        return mode, size


class SFTP:
    def __init__(self, session, target, cancel=None):
        self.session, self.target = session, target
        self.cancel = cancel or Event()
        self.process = None
        self.serial = 0

    def __enter__(self):
        self.session.check(self.target)
        self.process = subprocess.Popen(self.target.command(), stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, bufsize=0)
        ready = False
        try:
            self.send(bytes([INIT]) + u32(3))
            reply = self.receive()
            if reply.number(1) != VERSION or reply.number() != 3:
                raise ValueError("Server does not support SFTP v3")
            ready = True
            return self
        finally:
            if not ready:
                self.close()

    def __exit__(self, *args):
        self.close()

    def close(self):
        if not self.process:
            return
        self.process.stdin.close()
        self.process.stdout.close()
        try:
            self.process.wait(timeout=1)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
        self.process = None

    def checkpoint(self):
        if self.cancel.is_set():
            raise InterruptedError("Transfer stopped")

    def send(self, packet):
        data = memoryview(u32(len(packet)) + packet)
        pipe = self.process.stdin
        while data:
            if not select.select([], [pipe], [], 12)[1]:
                raise TimeoutError("SFTP write timed out")
            data = data[os.write(pipe.fileno(), data[:4096]):]

    def receive(self):
        deadline = time.monotonic() + 15
        pipe = self.process.stdout

        def read(count):
            data = bytearray()
            while len(data) < count:
                if not select.select([pipe], [], [], max(0, deadline - time.monotonic()))[0]:
                    raise TimeoutError("SFTP read timed out")
                part = pipe.read(count - len(data))
                if not part:
                    raise ConnectionError("SSH session ended or SFTP is unavailable")
                data.extend(part)
            return data
        size = int.from_bytes(read(4))
        if not 5 <= size <= 2**20:
            raise ValueError("Invalid SFTP packet length")
        return Packet(read(size))

    def request(self, op, data):
        self.serial += 1
        self.send(bytes([op]) + u32(self.serial) + data)
        return self.serial

    def response(self, expected):
        reply = self.receive()
        kind, serial = reply.number(1), reply.number()
        if kind == STATUS:
            code = reply.number()
            if code != 0:
                raise Status(code, reply.blob().decode(errors="replace"))
        if kind != expected:
            raise ValueError("Unexpected SFTP response type")
        return serial, reply

    def call(self, op, data, expected=STATUS):
        sent = self.request(op, data)
        serial, reply = self.response(expected)
        if serial != sent:
            raise ValueError("Unexpected SFTP request ID")
        return reply

    def named(self, path, op=REALPATH):
        reply = self.call(op, string(path), NAME)
        if reply.number() != 1:
            raise ValueError("Invalid SFTP path response")
        value = reply.blob().decode()
        if not valid_path(value) or not value.startswith("/"):
            raise ValueError("Invalid absolute path")
        return value

    def directory(self, path):
        if not stat.S_ISDIR(self.call(STAT, string(path), ATTRS).attrs()[0]):
            raise NotADirectoryError(path)
        return path

    def cwd(self):
        try:
            path = self.named(f"/proc/{self.target.pid}/cwd", READLINK)
        except Status as error:
            if error.code not in (2, 3, 8):
                raise
            if not self.target.directory:
                return None
            path = self.target.directory
        return self.directory(path)

    def absolute(self, path, base):
        if path.startswith("/"):
            return path
        if path == "~" or path.startswith("~/"):
            return posixpath.join(self.named("."), path[2:])
        if not base or path.startswith("~"):
            raise ValueError("Enter an absolute path or a path starting with ~/")
        return posixpath.join(base, path)

    @contextmanager
    def handle(self, path, flags=1):
        if flags == 1 and not stat.S_ISREG(self.call(STAT, string(path), ATTRS).attrs()[0]):
            raise ValueError("Choose a regular file")
        if flags:
            attrs = u32(4) + u32(0o600) if flags != 1 else u32(0)
            req = self.call(OPEN, string(path) + u32(flags) + attrs, HANDLE)
        else:
            req = self.call(OPENDIR, string(path), HANDLE)
        handle = string(req.blob())
        try:
            yield handle
        finally:
            if self.process:
                self.call(CLOSE, handle)

    def process_file(self, path):
        try:
            with self.handle(path) as handle:
                data = self.call(READ, handle + struct.pack(">QI", 0, 8192), DATA)
                return data.blob().decode()
        except Status as error:
            if error.code not in (2, 3, 8):
                raise

    def foreground(self, preview=False):
        info = self.process_file(f"/proc/{self.target.pid}/stat")
        if info is None:
            return  # Some servers do not expose Linux procfs.
        fields = info.rpartition(")")[2].split()
        if len(fields) < 6 or not fields[5].isdecimal() or int(fields[5]) < 1:
            raise Unconfirmed()
        if fields[2] != fields[5]:
            if preview:
                raise Unconfirmed()
            job = self.process_file(f"/proc/{fields[5]}/comm")
            if job and job.strip() in ("ssh", "mosh-client"):
                raise Unconfirmed()

    def read_range(self, handle, offset, count):
        """Pipeline up to sixteen requests and allow out-of-order replies."""
        pending = {}
        data = bytearray(count)

        def request(start, length):
            serial = self.request(READ, handle + struct.pack(">QI", offset + start, length))
            pending[serial] = start, length
        for start in range(0, count, BLOCK):
            request(start, min(BLOCK, count - start))
        while pending:
            serial, packet = self.response(DATA)
            if serial not in pending:
                raise ValueError("Unknown SFTP read ID")
            start, length = pending.pop(serial)
            chunk = packet.blob()
            if not 0 < len(chunk) <= length:
                raise ValueError("Invalid SFTP read length")
            data[start:start + len(chunk)] = chunk
            if len(chunk) < length:
                request(start + len(chunk), length - len(chunk))
        return bytes(data)

    def complete(self, text, base):
        prefix, _, partial = text.rpartition("/")
        folder = self.absolute(prefix + "/" if "/" in text else ".", base)
        matches, scanned = [], 0
        with self.handle(folder, 0) as handle:
            while scanned < 20000:
                self.checkpoint()
                try:
                    packet = self.call(READDIR, handle, NAME)
                except Status as error:
                    if error.code == 1:
                        break
                    raise
                count = packet.number()
                if not count:
                    break
                for _ in range(min(count, 20000 - scanned)):
                    scanned += 1
                    raw = packet.blob()
                    packet.blob()
                    mode, _ = packet.attrs()
                    name = raw.decode(errors="surrogateescape")
                    if not valid_path(name) or name in (".", "..") or not name.startswith(partial):
                        continue
                    if name.startswith(".") and not partial:
                        continue
                    if stat.S_ISLNK(mode):
                        try:
                            mode, _ = self.call(STAT, string(posixpath.join(folder, name)), ATTRS).attrs()
                        except Status as error:
                            if error.code in (2, 3):
                                continue
                            raise
                    if stat.S_ISDIR(mode):
                        matches.append((prefix + "/" if "/" in text else "") + name + "/")
        return sorted(matches)

    def upload(self, local, folder, progress):
        self.checkpoint()
        self.session.check(self.target)
        self.foreground()
        self.directory(folder)
        temporary = posixpath.join(folder, ".embodied-" + secrets.token_hex(16))
        owned = False
        try:
            if not valid_path(local.name) or not local.is_file():
                raise ValueError("Choose a regular file with a printable name")
            with local.open("rb") as source, self.handle(temporary, 2 | 8 | 32) as handle:
                owned = True  # WRITE | CREAT | EXCL
                size = os.fstat(source.fileno()).st_size
                offset = 0
                while chunk := source.read(BLOCK):
                    self.checkpoint()
                    self.call(WRITE, handle + struct.pack(">Q", offset) + string(chunk))
                    offset += len(chunk)
                    progress(offset, size)
                if offset != size:
                    raise ValueError("File changed during upload")
            self.session.check(self.target)
            self.foreground()
            for number in range(1, 1001):
                self.checkpoint()
                name = local.name if number == 1 else f"{local.stem} {number}{local.suffix}"
                path = posixpath.join(folder, name)
                try:
                    # SFTP v3 RENAME fails if the destination exists.
                    self.call(RENAME, string(temporary) + string(path))
                except Status as error:
                    if error.code != 4:
                        raise
                    self.call(LSTAT, string(path), ATTRS)
                    continue
                owned = False
                return path
            raise FileExistsError(local.name)
        finally:
            if owned:
                self.call(REMOVE, string(temporary))


class RemoteFile:
    """Keep the open handle stable across seeks. Cache at most 8 MiB."""
    def __init__(self, channel, path, handle):
        mode, self.size = channel.call(FSTAT, handle, ATTRS).attrs()
        if not stat.S_ISREG(mode) or self.size is None:
            raise ValueError("File size or type unavailable")
        self.channel, self.path, self.handle = channel, path, handle
        self.cache = OrderedDict()
        self.lock = Lock()

    def read(self, offset, count):
        with self.lock:
            result = bytearray()
            while len(result) < count and offset < self.size:
                self.channel.checkpoint()
                index, start = divmod(offset, CHUNK)
                if index not in self.cache:
                    if len(self.cache) == 16:
                        self.cache.popitem(last=False)
                    length = min(CHUNK, self.size - index * CHUNK)
                    self.cache[index] = self.channel.read_range(self.handle, index * CHUNK, length)
                self.cache.move_to_end(index)
                chunk = self.cache[index][start:start + count - len(result)]
                result.extend(chunk)
                offset += len(chunk)
            return bytes(result)

    def copy(self, output):
        for offset in range(0, self.size, CHUNK):
            output.write(self.read(offset, CHUNK))


@contextmanager
def open_remote(session, target, path, cancel):
    with SFTP(session, target, cancel) as channel:
        channel.foreground(preview=True)
        base = None if path.startswith(("/", "~/")) else channel.cwd()
        absolute = channel.named(channel.absolute(path, base))
        with channel.handle(absolute) as handle:
            yield RemoteFile(channel, absolute, handle)
