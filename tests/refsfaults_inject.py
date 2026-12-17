#!/usr/bin/env python3
"""Optional Linux seccomp injector for faults.sh on hosts without ptrace.

Simple rules deny all matching calls. Ref tests need an ordinal, so the
parent receives notifications and allows every call except the selected one.
Requires Python 3.9+, libseccomp 2.5+ and SECCOMP_USER_NOTIF_FLAG_CONTINUE.
"""
import ctypes as c
import errno
import os
import select
import socket
import sys

lib = c.CDLL("libseccomp.so.2")
lib.seccomp_init.restype = c.c_void_p
ALLOW, ERRNO, NOTIFY, CONTINUE = 0x7fff0000, 0x50000, 0x7fc00000, 1


class Comparison(c.Structure):
    _fields_ = [("arg", c.c_uint), ("op", c.c_uint),
                ("mask", c.c_uint64), ("value", c.c_uint64)]


class Request(c.Structure):
    _fields_ = [("id", c.c_uint64), ("pid", c.c_uint32), ("flags", c.c_uint32),
                ("nr", c.c_int), ("arch", c.c_uint32), ("ip", c.c_uint64),
                ("args", c.c_uint64 * 6)]


class Response(c.Structure):
    _fields_ = [("id", c.c_uint64), ("value", c.c_int64),
                ("error", c.c_int32), ("flags", c.c_uint32)]


def check(result):
    if result < 0:
        raise OSError(-result, os.strerror(-result))
    return result


def run_child(channel, calls, error):
    ctx = c.c_void_p(lib.seccomp_init(ALLOW))
    action = NOTIFY if channel else ERRNO | error
    for number, name in calls.items():
        # SCMP_CMP_MASKED_EQ on openat's flags for the F1 temporary file probe.
        cmp = c.byref(Comparison(2, 7, os.O_TMPFILE, os.O_TMPFILE)) if name == "TMPFILE" else None
        check(lib.seccomp_rule_add_array(ctx, action, number, int(cmp is not None), cmp))
    check(lib.seccomp_load(ctx))
    if channel:
        listener = check(lib.seccomp_notify_fd(ctx))
        socket.send_fds(channel, [b"x"], [listener])
        os.close(listener)
    os.execvp(sys.argv[2], sys.argv[2:])


def supervise(fd, calls, when, error):
    req, resp = c.POINTER(Request)(), c.POINTER(Response)()
    check(lib.seccomp_notify_alloc(c.byref(req), c.byref(resp)))
    poll = select.poll()
    poll.register(fd, select.POLLIN)
    count = 0
    with open(os.environ["REF_TRACE"], "w") as trace:
        while poll.poll()[0][1] & select.POLLIN:
            c.memset(req, 0, c.sizeof(Request))
            check(lib.seccomp_notify_receive(fd, req))
            count += 1
            fail = count == when
            print(calls[req.contents.nr], "()", "(INJECTED)" if fail else "", file=trace)
            resp.contents.id = req.contents.id
            resp.contents.error = -error if fail else 0
            resp.contents.flags = 0 if fail else CONTINUE
            check(lib.seccomp_notify_respond(fd, resp))


def main():
    names, *options = sys.argv[1].split(":")
    calls = {}
    for name in names.split(","):
        symbol = "openat" if name == "TMPFILE" else name
        calls[check(lib.seccomp_syscall_resolve_name(symbol.encode()))] = name
    args = dict(option.split("=") for option in options)
    error = getattr(errno, args.get("error", "EIO"))
    if "when" not in args:
        run_child(None, calls, error)
    # when=0 records a clean run. Injection requests select one syscall name.
    parent, child = socket.socketpair()
    pid = os.fork()
    if pid == 0:
        parent.close()
        run_child(child, calls, error)
    child.close()
    listener, = socket.recv_fds(parent, 1, 1)[1]
    supervise(listener, calls, int(args["when"]), error)
    return os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])


if __name__ == "__main__":
    sys.exit(main())
