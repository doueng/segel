"""Byte relay used by KernelNetem: unix2tcp LISTEN_PATH HOST:PORT or
tcp2unix HOST:PORT TARGET_PATH. One thread pair per connection; half-close
and reset are passed through."""
import os
import socket
import sys
import threading


def pump(a, b):
    try:
        while True:
            d = a.recv(65536)
            if not d:
                b.shutdown(socket.SHUT_WR)
                return
            b.sendall(d)
    except OSError:
        # close() alone leaves the other thread's recv() blocked and the socket
        # open under it, so the far side never hears that this one is gone.
        for s in (a, b):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            s.close()


def serve(lsock, connect):
    # A client that connects before both relays listen is refused.
    print('listening', flush=True)
    while True:
        c, _ = lsock.accept()
        try:
            v = connect()
        except OSError:
            c.close()
            continue
        for s in (c, v):
            if s.family == socket.AF_INET:
                # A reset lost on the link is never sent again; only a probe
                # finds out that the peer is gone.
                s.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
                s.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPIDLE, 1)
                s.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPINTVL, 1)
                s.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPCNT, 100)
        threading.Thread(target=pump, args=(c, v), daemon=True).start()
        threading.Thread(target=pump, args=(v, c), daemon=True).start()


def main(mode, a, b):
    if mode == 'unix2tcp':
        if os.path.exists(a):
            os.unlink(a)
        ls = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        ls.bind(a)
        host, port = b.rsplit(':', 1)
        ls.listen(64)
        serve(ls, lambda: socket.create_connection((host, int(port))))
    else:
        host, port = a.rsplit(':', 1)
        ls = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        ls.bind((host, int(port)))
        ls.listen(64)

        def connect():
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.connect(b)
            return s
        serve(ls, connect)


if __name__ == '__main__':
    main(*sys.argv[1:4])
