# /// script
# requires-python = ">=3.10"
# dependencies = ["psycopg[binary]>=3.2"]
# ///
"""Repro for yugabyte/yugabyte-db#38543: a dropped role is missed when the
server closes through od_router_detach.

Role R gets two idle, logged-in backends in its Connection Manager pool
(sessions A and B each ran a query at the same time). An admin drops R.

B then runs one statement. Its first step looks up R, so the backend sends
YbObjectDropped. The statement catches that error and then sends a big
NOTICE and sleeps, so ReadyForQuery comes only seconds after the notice.

- control: B reads the whole reply. ConnMgr applies YbObjectDropped at
  ReadyForQuery and marks R's routes inactive, so A is refused next.
- detach:  B does not read and resets its socket during the sleep. ConnMgr
  has parsed YbObjectDropped but not ReadyForQuery, and is stuck flushing the
  notice to B, so it closes the server through od_router_detach. Without the fix the flag is lost there,
  R's routes stay active, and A's next query still runs on the other backend.

Usage: uv run repro.py --host 127.0.0.1 --port 5433 [--tries 10]
Exit code 1 if the bug reproduced (A still served after a detach trial).
"""
import argparse
import socket
import struct
import sys
import threading
import time

import psycopg

ADMIN = dict(user="yugabyte", dbname="yugabyte")
ROLE = "r38543"


def connect(args, **kw):
    return psycopg.connect(host=args.host, port=args.port, autocommit=True, **kw)


def startup(sock, user, db):
    body = struct.pack("!I", 196608)
    for k, v in (("user", user), ("database", db)):
        body += k.encode() + b"\0" + v.encode() + b"\0"
    body += b"\0"
    sock.sendall(struct.pack("!I", len(body) + 4) + body)
    return read_until_ready(sock)


def query_msg(sql):
    b = sql.encode() + b"\0"
    return b"Q" + struct.pack("!I", len(b) + 4) + b


def read_until_ready(sock):
    """Read a whole reply; return the message types seen."""
    seen, buf = [], b""
    while True:
        while len(buf) < 5:
            chunk = sock.recv(1 << 20)
            if not chunk:
                return seen
            buf += chunk
        typ, ln = buf[0:1], struct.unpack("!I", buf[1:5])[0]
        while len(buf) < 1 + ln:
            chunk = sock.recv(1 << 20)
            if not chunk:
                return seen
            buf += chunk
        if typ == b"E" and not seen:
            raise RuntimeError("error: %r" % buf[5:1 + ln])
        if typ == b"R" and struct.unpack("!I", buf[5:9])[0] != 0:
            raise RuntimeError("needs a password; run with trust auth")
        seen.append(typ.decode())
        buf = buf[1 + ln:]
        if typ == b"Z":
            return seen


def a_is_served(conn):
    try:
        conn.execute("SELECT 1").fetchone()
        return True
    except psycopg.Error as e:
        return "refused: " + str(e).strip().splitlines()[0]


def two_backends(a, b):
    """Make A and B run a query at the same time, so R's pool keeps two
    logged-in backends after both go idle."""
    a.execute("BEGIN")
    a.execute("SELECT 1").fetchone()  # A holds backend 1
    b.sendall(query_msg("SELECT 1"))  # B has to get backend 2
    read_until_ready(b)
    a.execute("COMMIT")


def trial(args, mode):
    with connect(args, **ADMIN) as c:
        c.execute(f"DROP ROLE IF EXISTS {ROLE}")
        c.execute(f"CREATE ROLE {ROLE} LOGIN")
    a = connect(args, user=ROLE, dbname="yugabyte")
    b = socket.socket()
    if mode == "detach":
        b.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1024)
    b.connect((args.host, args.port))
    startup(b, ROLE, "yugabyte")
    two_backends(a, b)

    with connect(args, **ADMIN) as c:
        c.execute(f"DROP ROLE {ROLE}")
    time.sleep(args.settle)

    sql = ("DO $$ BEGIN "
           "BEGIN PERFORM session_user::text; EXCEPTION WHEN others THEN NULL; END; "
           f"RAISE NOTICE '%', repeat('x', {args.notice}); "
           f"PERFORM pg_sleep({args.sleep}); END $$")
    b.sendall(query_msg(sql))
    if mode == "control":
        seen = read_until_ready(b)
        b.close()
    else:
        seen = None
        time.sleep(args.stall)  # backend is done; ConnMgr stalls flushing the notice to B
        b.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        b.close()  # RST, with ConnMgr's write to B still pending
    time.sleep(args.settle)
    served = a_is_served(a)
    a.close()
    return served, seen


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=5433)
    p.add_argument("--tries", type=int, default=10)
    p.add_argument("--settle", type=float, default=1.5)
    p.add_argument("--stall", type=float, default=1.0)
    p.add_argument("--sleep", type=float, default=4.0, help="backend sleep after the notice")
    p.add_argument("--notice", type=int, default=32 << 20, help="notice size in bytes")
    args = p.parse_args()

    ctl, seen = trial(args, "control")
    print(f"control (B reads the reply, {''.join(seen)}): A after DROP ROLE -> {ctl}")
    if ctl is True:
        print("control did not refuse A; ConnMgr does not apply YbObjectDropped here at all")
        return 2

    reproduced = 0
    for i in range(args.tries):
        served, _ = trial(args, "detach")
        print(f"detach try {i:2d}: A after DROP ROLE -> {'SERVED' if served is True else served}")
        reproduced += served is True
    print(f"\n{reproduced}/{args.tries} detach trials left the dropped role's session A served")
    return 1 if reproduced else 0


if __name__ == "__main__":
    sys.exit(main())
