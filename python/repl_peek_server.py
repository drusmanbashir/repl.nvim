"""Serve quiet peeks in IPython's namespace and apply its history settings."""


def __nvim_configure_history():
    """Apply the REPL's durability settings after IPython loads its config."""
    import sqlite3

    try:
        shell = get_ipython()  # noqa: F821 - IPython builtin
    except NameError:
        return
    history = getattr(shell, "history_manager", None)
    if history is None or not isinstance(history.db, sqlite3.Connection):
        return

    def configure(db):
        if not db.execute("PRAGMA database_list").fetchone()[2]:
            return  # SQLite cannot enable WAL for in-memory history.
        autocommit_disabled = getattr(db, "autocommit", None) is False
        if autocommit_disabled:
            db.autocommit = True  # The PRAGMAs require no active transaction.
        try:
            mode = db.execute("PRAGMA journal_mode").fetchone()[0]
            if mode != "wal":
                mode = db.execute("PRAGMA journal_mode=WAL").fetchone()[0]
            db.execute("PRAGMA synchronous=FULL")
            if mode != "wal" or db.execute("PRAGMA synchronous").fetchone()[0] != 2:
                raise sqlite3.OperationalError("WAL and FULL are required for REPL history")
        finally:
            if autocommit_disabled:
                db.autocommit = False

    previous_factory = history.connection_options.get("factory", sqlite3.Connection)

    def factory(*args, **kwargs):
        db = previous_factory(*args, **kwargs)
        try:
            configure(db)
        except sqlite3.Error:
            db.close()
            raise
        return db

    # The writer may already have opened its connection. Reopen it in its own
    # thread so it uses the same policy even with SQLite's thread checks enabled.
    writer = history.save_thread
    if writer is not None:
        writer.stop()
    try:
        configure(history.db)
        history.connection_options["factory"] = factory
    except sqlite3.Error as exc:
        history.log.warning("Could not configure REPL history: %s", exc)
    finally:
        if writer is not None:
            history.save_thread = type(writer)(history)
            history.save_thread.start()


def __nvim_peek_boot(reap_paths=None):
    import atexit
    from contextlib import contextmanager
    import fcntl
    import os
    from pathlib import Path
    import socket
    import stat
    import threading

    @contextmanager
    def locked(path):
        with path.with_name(".lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            yield

    def remove_orphan(path):
        try:
            if not stat.S_ISSOCK(path.lstat().st_mode):
                return
        except FileNotFoundError:
            return
        with socket.socket(socket.AF_UNIX) as probe:
            probe.settimeout(0.05)
            try:
                probe.connect(str(path))
            except ConnectionRefusedError:
                path.unlink()
            except OSError:
                pass

    if reap_paths is not None:
        for name in reap_paths:
            path = Path(name)
            try:
                with locked(path):
                    remove_orphan(path)
            except FileNotFoundError:
                pass
        return

    limit = int(os.environ.get("NVIM_REPL_PEEK_MAX_CHARS") or 4000)
    base = os.environ.get("DL_RUNTIME_DIR") or os.environ.get("XDG_RUNTIME_DIR") or "/tmp"
    pane = os.environ.get("TMUX_PANE")
    kitty_pid, child = os.environ.get("KITTY_PID"), os.environ.get("KITTY_WINDOW_ID")
    if pane:
        name = f"t{pane.lstrip('%')}.sock"
    elif kitty_pid and kitty_pid.isdecimal() and child and child.isdecimal():
        name = f"k{kitty_pid}-{child}.sock"
    else:
        return
    path = Path(base) / "nvim-peek" / name
    namespace = globals()

    def resolve():
        try:
            shell = get_ipython()  # noqa: F821 - IPython builtin
        except NameError:
            return namespace
        user_ns = getattr(shell, "user_ns", None)
        return user_ns if isinstance(user_ns, dict) else namespace

    def answer(expression):
        try:
            ns = resolve()
            return "ok\n" + repr(eval(compile(expression, "<peek>", "eval"), ns, ns))
        except BaseException as exc:  # noqa: BLE001 - every failure is one answer
            return "err:" + type(exc).__name__

    def serve(server):
        while True:
            try:
                conn, _ = server.accept()
            except OSError:
                return
            try:
                conn.settimeout(5)
                request = b""
                while b"\n" not in request and len(request) < 65536:
                    chunk = conn.recv(4096)
                    if not chunk:
                        break
                    request += chunk
                expression = request.split(b"\n", 1)[0].decode("utf-8", "replace").strip()
                if expression:
                    conn.sendall(answer(expression)[:limit].encode("utf-8", "replace"))
            except BaseException:  # noqa: BLE001 - one bad client never ends the server
                pass
            finally:
                try:
                    conn.close()
                except BaseException:  # noqa: BLE001
                    pass

    server = socket.socket(socket.AF_UNIX)
    try:
        path.parent.mkdir(mode=0o700, exist_ok=True)
        with locked(path):
            remove_orphan(path)
            server.bind(str(path))
            path.chmod(0o600)
            server.listen(4)
            owner = path.stat()
    except OSError:
        server.close()
        return

    def cleanup():
        try:
            with locked(path):
                current = path.lstat()
                if (current.st_dev, current.st_ino) == (owner.st_dev, owner.st_ino):
                    path.unlink()
        except FileNotFoundError:
            pass

    atexit.register(cleanup)
    threading.Thread(target=serve, args=(server,), daemon=True).start()


import sys as __nvim_sys

if __nvim_sys.argv[1:2] == ["--reap-peek-sockets"]:
    __nvim_peek_boot(__nvim_sys.argv[2:])
else:
    __nvim_configure_history()
    __nvim_peek_boot()
del __nvim_configure_history, __nvim_peek_boot, __nvim_sys
