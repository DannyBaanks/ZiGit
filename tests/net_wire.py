"""Offline smart protocol requests shared by diff and fault probes."""
import subprocess
import sys


def pkt(data):
    return b"%04x" % (len(data) + 4) + data


def receive():
    oid = subprocess.check_output(["git", "-C", "source", "rev-parse", "HEAD"]).strip()
    pack = subprocess.check_output(["git", "-C", "source", "pack-objects", "--stdout", "--revs"], input=oid+b"\n")
    data = b""
    for ref in [b"main", b"topic"]:
        caps = b"" if data else b"\0report-status atomic"
        data += pkt(b"0"*len(oid) + b" " + oid + b" refs/heads/" + ref + caps + b"\n")
    return data + b"0000" + pack


def request(mode):
    if mode == "refs":
        return pkt(b"command=ls-refs\n") + b"0001" + pkt(b"symrefs\n") + pkt(b"peel\n") + b"0000"
    if mode == "push":
        return receive()
    if mode == "daemon-push":
        return pkt(b"git-receive-pack /sink\0host=localhost\0") + receive()
    if mode == "daemon-v2":
        return pkt(b"git-upload-pack /source\0host=localhost\0\0version=2\0") + request("refs") + b"0000"
    raise ValueError(mode)


if __name__ == "__main__":
    sys.stdout.buffer.write(request(sys.argv[1]))
