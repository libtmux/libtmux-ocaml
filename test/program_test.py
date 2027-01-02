"""Outer: programs run to removal, or refused on an older tmux, in Unix and Eio."""

import json
import os
import re
import subprocess
import time
from pathlib import Path

from support.tmux_fixture import TmuxFixture, test_tmux_binaries

build = Path(__file__).resolve().parents[1] / "_build/default/test"
peer = build / "program_peer.exe"
standin = build / "tmux_standin.exe"
example = build.parent / "examples/native_program.exe"
# The first release that runs a program, and the newest one before it.
SINCE = (3, 7, "")
# The first release where run-shell in a hook prints to the control client
# (and 3.5 through 3.7c can crash if the client exits before it prints).
HOOK_PRINTS_TO_CLIENT = (3, 5, "")
# The first release that reports no process once a pane's terminal is closed.
HIDES_CLOSED = (3, 8, "")
# The first release that reports no end for a program taken out of its pane.
HIDES_EMPTIED = (3, 8, "a")
BELOW_SINCE = "3.6b"
UNTOUCHED = (b"$0 fixture\n", b"fixture @0 %0 0\n", b"")
# The exchange timeout of the client whose window creation a hook fails.
ABANDONED_TIMEOUT = 0.25
ARGUMENTS = ["a b", "$HOME", "", "semi;", ";", "#{pid}", "-x"]
EXPECTED = [
    "exits at once: exited 7",
    "stopped after exit: exited 7",
    "signals itself: signal 15",
    "literal arguments: exited 7",
    "final screen: stdout λ | stderr",
    "program alone: exited 7",
    "program alone, named like a variable: exited 0",
    "vt and unicode: exited 0",
    "alternate screen: exited 0",
    "missing executable: exited 1",
    "missing executable alone: exited 127",
    "stopped while running: signal 15",
    "stopped again: signal 15",
    "waited after stop: signal 15",
    "stopped ignoring TERM: signal 9",
    "stopped handling TERM: exited 3",
    "exits beside a child that writes: exited 7",
    "stopped beside it: exited 7",
    "removed by another caller: no exit, nothing left to remove",
    "scope: pane removed on return and on exception",
    "stopped behind a full queue: signal 15",
    "scope that leaves a full queue: pane removed",
    "stopped after cancelled wait: signal 15",
    "cancellation: program kept, scope removed",
    "NUL in an argument: invalid input",
    "too many arguments: program arguments limited to 4096",
    "too many variables: spawn environment limited to 256",
    "a request over the limit: encoded command bytes limited to 1048576",
    "refused starts: windows created: 0",
    "cleanup: every program pane is gone, the session remains",
]
# Two callers of one handle, then a program whose state replies are cut, then
# commands on both sides of the longest one that is compared.
RACED = [
    "waited beside a stop: signal 15",
    "that stop: signal 15",
    "read past cut replies: exited 7",
    "that stop too: exited 7",
    "start cancelled past a cut reply: the program is gone",
    "a pane without a terminal: respawned",
    "a pane without a terminal, stop: respawned",
    "a terminal that stays open: exited 7",
    "a pane that goes meanwhile: exited 7",
    "a pane that goes after the exit: exited 0",
    "respawned as it is removed: the other process runs on",
    "removed late, stop: signal 15",
    "removed late beside others, stop: signal 15",
    "removed too late, second stop: signal 15",
    "16000 bytes, start command compared: exited 0",
    "17000 bytes, start command not compared: exited 0",
]
# Another client takes the program out of its pane.
EMPTIED = [
    "emptied, wait: signal 1",
    "emptied, stop: signal 1",
    "outlives an emptied pane, stop: signal 15",
]
# A command of another client still reads the pane's output.
PIPED = [
    "piped, wait: exited 7",
    "piped, stop: exited 7",
    "piped, rows in the log: 20000",
    "piped for longer, wait: exited 7",
    "piped for longer, stop: exited 7",
]
# Hooks that block the queue tmux runs event hooks in.
SLOW_HOOK = dict.fromkeys(
    ["window-linked", "window-renamed", "window-layout-changed", "pane-died"],
    "run-shell 'sleep 0.05'",
)
HOOKED = [
    *["beside a slow hook: exited 7, stopped: exited 7"] * 10,
    "running, replaced, wait: respawned, screen: respawned, stop: respawned",
]
LAST = [
    "in the daemon's last pane, wait: exited 7",
    "in the daemon's last pane, stop: exited 7",
]
KEPT = ["detached before the pane is gone: no exit"]
# A hook of the daemon still runs, and then prints, when the client has closed.
PRINTING_HOOK = {"after-kill-pane": "run-shell 'sleep 0.3; echo saved'"}
# The marker that ends a list of commands has this hook.
MARKER_HOOK = "after-display-message"
# Callers of the Eio client that go away: alone, with the client's switch, and
# with it while another fiber closes the client.
INTERRUPTED = [
    line
    for how in ["", " with its client", " beside a close"]
    for line in [
        f"start cancelled{how} before the program: nothing is left",
        f"start cancelled{how} after it: the program is gone",
        f"scope cancelled{how}: the program is gone",
    ]
] + [
    "start beside a close: nothing is left",
    *[
        f"{call} {how} after the program: the program is gone"
        for how in ["beside a close", "past its client's switch"]
        for call in ["start", "scope"]
    ],
    "scope cancelled: the program handled TERM",
    "stop cancelled during the grace: the program is gone",
    "closed in a cancelled scope: its pane stays",
    "wait beside a close: closed",
]
CREATED = {"after-new-window": "wait-for -S created"}
# Callers that go away while slow commands of others are queued ahead of them.
SLOW_COMMAND = {"after-set-option": "run-shell 'sleep 0.05'"}
QUEUED = [
    "cancelled start returns: before the queue is empty",
    "windows it created: 0",
    "cancelled stop returns: before the queue is empty",
    "its pane is removed",
    "close beside a queued start returns: before the queue is empty",
    "windows that start created: 0",
]
# A close waits for the calls that end a program, up to a limit.
LIMITED = [
    "cancelled scopes that close each other's client: both end",
    "a second close: ends with the first",
    "stop beside a close, with a long grace: signal 9",
    "32 slow stops beside a close: 32 exits",
]
# More scopes than a client admits commands, all ending together.
CROWD = [
    "panes left by 100 scopes that returned together: 0",
    "panes left by 100 scopes cancelled together: 0",
]
# Another client starts a process in the program's pane.
RESPAWNED = [
    "respawned, wait: respawned",
    "respawned, screen: respawned",
    "respawned, stop: respawned",
    "respawned, asked again, wait: respawned",
    "respawned, asked again, screen: respawned",
    "respawned, asked again, stop: respawned",
    "respawned: the other process was left alone",
    "respawned and ended, wait: respawned",
    "respawned and ended, stop: respawned",
    "same command again, wait: respawned",
    "same command again, stop: respawned",
    "respawned during a wait: respawned",
    "stop after it: respawned",
    "respawned in a scope: respawned",
    "that scope: the other process runs on",
    "a scope that raised: the other process runs on",
    "ended before it, wait: exited 7",
    "ended before it, screen: respawned",
    "ended before it, stop: respawned",
    "ended before it, wait again: exited 7",
    "ended before it: the other process runs on",
    "ended before it, stop without a pane: respawned",
    "outlives its pane, stop: respawned",
    "outlives its pane: the other process runs on",
    "closed its terminal, stop: signal 15",
]


def listed(fixture: TmuxFixture) -> tuple[bytes, bytes, bytes]:
    panes = "#{session_name} #{window_id} #{pane_id} #{pane_dead}"
    return (
        fixture.command("list-sessions", "-F", "#{session_id} #{session_name}").stdout,
        fixture.command("list-panes", "-a", "-F", panes).stdout,
        fixture.command("list-clients").stdout,
    )


def numbered(fixture: TmuxFixture) -> int:
    """Create and remove a window; tmux never uses a window number twice."""
    made = fixture.command("new-window", "-d", "-P", "-F", "#{window_id}", "cat")
    window = made.stdout.decode().strip()
    fixture.command("kill-window", "-t", window)
    return int(window[1:])


def refused(
    fixture: TmuxFixture,
    backend: str,
    binary: str,
    release: str,
    environment: dict[str, str],
) -> list[str]:
    before = numbered(fixture)
    result = subprocess.run(
        [str(peer), binary, str(fixture.socket), backend, "refused", ""],
        env=environment,
        capture_output=True,
        timeout=20,
        check=False,
    )
    assert result.returncode == 0, (binary, backend, result.stderr)
    lines = [
        f"{call} refused: tmux {release}"
        for call in ["Program.start", "Program.with_", "Client.program_state"]
    ]
    assert result.stdout.decode().splitlines() == lines, result.stdout
    assert listed(fixture) == UNTOUCHED
    made = numbered(fixture) - before - 1
    assert made == 0, f"refused calls made {made} windows"
    return lines


def abandoned(fixture: TmuxFixture) -> float:
    """Start programs where a hook fails a step; return when their windows must be gone."""
    # tmux keeps the placeholder's window only once the last option is set.
    steps = ["after-new-window", "after-set-option"]
    cases = [(hook, backend) for hook in steps for backend in ["unix", "eio"]]
    for number, (hook, backend) in enumerate(cases, start=1):
        fixture.command("set-hook", "-g", hook, "select-pane -t %4294967294")
        result = subprocess.run(
            [
                str(peer),
                fixture.binary,
                str(fixture.socket),
                backend,
                "abandoned",
                str(ABANDONED_TIMEOUT),
            ],
            env=fixture.environment,
            capture_output=True,
            timeout=20,
            check=False,
        )
        assert result.returncode == 0, (fixture.binary, backend, result.stderr)
        assert result.stdout == b"Program.start: outcome unknown\n", result.stdout
        # tmux made the window, and the caller holds nothing that names it.
        made = f"fixture @{number} %{number} 0".encode()
        assert made in listed(fixture)[1].splitlines(), listed(fixture)
        fixture.command("set-hook", "-gu", hook)
    return time.monotonic() + 8 * ABANDONED_TIMEOUT + 2


def documented(fixture: TmuxFixture, release: str, supported: bool) -> None:
    """Run the README's program on a private daemon of its own."""
    result = subprocess.run(
        [str(example), fixture.binary],
        env=fixture.environment,
        capture_output=True,
        timeout=20,
        check=False,
    )
    assert result.returncode == 0, (fixture.binary, result.stderr)
    expected = (
        "screen: got: a b; $HOME\nexit status: 3\n"
        if supported
        else f"tmux {release} cannot run a program: needs 3.7\n"
    )
    assert result.stdout.decode() == expected, result.stdout
    print(f"PASS {release}: the documented program, {expected.splitlines()[-1]}")


def emptied(hides_emptied: bool) -> list[str]:
    """Return what the calls report once the program's pane is empty."""
    if not hides_emptied:
        return EMPTIED
    return [line.partition(":")[0] + ": respawned" for line in EMPTIED]


def respawned(hides_closed: bool) -> list[str]:
    """Return what the calls report; a hidden respawn reads as the program's."""
    return [
        line.replace(": respawned", ": exited 7")
        if hides_closed and line.startswith("same command again")
        else line
        for line in RESPAWNED
    ]


def shared(
    fixture: TmuxFixture,
    backend: str,
    mode: str,
    lines: list[str],
    *,
    hooks: dict[str, str] | None = None,
    held: bool = False,
    slow: float | None = None,
    socket: str | None = None,
    timeout: float = 20,
) -> list[str]:
    """Run one mode of the peer in which somebody else reaches the program too."""
    for name, command in (hooks or {}).items():
        fixture.command("set-hook", "-g", name, command)
    environment = dict(fixture.environment, TMUX_TMPDIR=fixture.directory.name)
    if held:
        environment["LIBTMUX_STANDIN_TMUX"] = fixture.binary
        environment["LIBTMUX_STANDIN_HOLD"] = fixture.directory.name
    if slow:
        environment["LIBTMUX_STANDIN_TMUX"] = fixture.binary
        environment["LIBTMUX_STANDIN_SLOW"] = str(slow)
    result = subprocess.run(
        [
            str(peer),
            str(standin) if held or slow else fixture.binary,
            socket or str(fixture.socket),
            backend,
            mode,
            fixture.directory.name,
        ],
        env=environment,
        capture_output=True,
        timeout=timeout,
        check=False,
    )
    assert result.stdout.decode().splitlines() == lines, (result.stdout, result.stderr)
    assert result.returncode == 0, (fixture.binary, result.stderr)
    for name in hooks or {}:
        fixture.command("set-hook", "-gu", name)
    assert listed(fixture) == UNTOUCHED
    return lines


def printed(fixture: TmuxFixture, backend: str) -> list[str]:
    """Close the client while a hook of its last command still has to print."""
    lines = ["before a hook prints: signal 15"]
    shared(fixture, backend, "printed", lines, hooks=PRINTING_HOOK)
    time.sleep(0.6)
    assert listed(fixture) == UNTOUCHED, "the hook's output ended the daemon"
    quiet = {MARKER_HOOK: "run-shell 'sleep 0.01'"}
    return lines + shared(fixture, backend, "printed", lines, hooks=quiet)


def outlived(
    fixture: TmuxFixture,
    backend: str,
    *,
    cut: bool = False,
    prints_to_client: bool = True,
) -> None:
    """Fail while a hook runs that prints later, and leave the daemon running."""
    # The hook of the last command of an exchange, or of a cut creation reply.
    hook = "after-new-window" if cut else MARKER_HOOK
    message = (
        b"truncated metadata row"
        if cut
        else b"outcome unknown: saved"
        if prints_to_client
        else b"deadline exceeded"
    )
    environment = dict(fixture.environment)
    if cut:
        environment["LIBTMUX_STANDIN_TMUX"] = fixture.binary
        environment["LIBTMUX_STANDIN_CUT"] = "1"
    fixture.command("set-hook", "-g", hook, "run-shell 'sleep 0.3; echo saved'")
    result = subprocess.run(
        [
            str(peer),
            str(standin) if cut else fixture.binary,
            str(fixture.socket),
            backend,
            "printed",
            fixture.directory.name,
        ],
        env=environment,
        capture_output=True,
        timeout=20,
        check=False,
    )
    assert message in result.stderr, result.stderr
    time.sleep(0.6)
    fixture.command("set-hook", "-gu", hook)
    if cut:
        # Nothing names the window, and nobody removes it.
        fixture.command("kill-window", "-t", "fixture:1")
    assert listed(fixture) == UNTOUCHED, "the hook's output ended the daemon"


def last(fixture: TmuxFixture, backend: str) -> list[str]:
    """Stop a program in the last pane of a daemon, which ends with that pane."""
    # The daemon reaches itself to remove the pane, by a path or a socket name.
    root = Path(fixture.directory.name)
    named = root / f"tmux-{os.getuid()}"
    named.mkdir(mode=0o700)
    odd = (root if backend == "unix" else named) / "a,b #S#[c]'d"
    daemon = [fixture.binary, "-S", str(odd), "-f", "/dev/null"]
    subprocess.run([*daemon, "new-session", "-d", "cat"], check=True, timeout=5)
    socket = str(odd) if backend == "unix" else odd.name
    try:
        return shared(fixture, backend, "last", LAST, socket=socket)
    finally:
        subprocess.run([*daemon, "kill-server"], capture_output=True, check=False)


def ran(fixture: TmuxFixture, backend: str) -> None:
    root = Path(fixture.directory.name)
    # The program records what it was given, prints to both streams and
    # exits only once tmux shows that output, so the final screen is
    # the same on every release.
    script = root / "program ; ignored"
    script.write_text(
        "#!/usr/bin/python3\n"
        "import json, os, pathlib, subprocess, sys\n"
        "pathlib.Path(os.environ['LIBTMUX_TEST_RECEIPT']).write_text("
        "json.dumps(dict(argv=sys.argv, cwd=os.getcwd())))\n"
        "print('stdout λ', flush=True)\n"
        "print('stderr', file=sys.stderr, flush=True)\n"
        f"show = {[fixture.binary, '-S', str(fixture.socket), 'capture-pane', '-p', '-t']!r}\n"
        "while 'stderr' not in subprocess.run(show + [os.environ['TMUX_PANE']],"
        " capture_output=True, check=True, text=True).stdout:\n"
        "    pass\n"
        "sys.exit(7)\n"
    )
    script.chmod(0o700)
    result = subprocess.run(
        [
            str(peer),
            fixture.binary,
            str(fixture.socket),
            backend,
            str(script),
            str(root),
        ],
        env=fixture.environment,
        capture_output=True,
        # Bounds every program the peer starts, two of them Python.
        timeout=20,
        check=False,
    )
    assert result.returncode == 0, (
        fixture.binary,
        backend,
        result.stdout,
        result.stderr,
    )
    assert result.stdout.decode().splitlines() == EXPECTED, result.stdout
    assert json.loads((root / "argv.json").read_text()) == {
        "argv": [str(script), *ARGUMENTS],
        "cwd": str(root),
    }
    assert json.loads((root / "single.json").read_text())["argv"] == [str(script)]
    assert listed(fixture) == UNTOUCHED


for binary in test_tmux_binaries():
    with TmuxFixture(binary) as outer:
        release = outer.command("-V").stdout.decode().split()[-1]
        parts = re.fullmatch(r"(\d+)\.(\d+)([a-z]?)", release)
        assert parts, release
        number = (int(parts[1]), int(parts[2]), parts[3])
        supported, hides_closed = number >= SINCE, number >= HIDES_CLOSED
        hides_emptied = number >= HIDES_EMPTIED
        gone_by = abandoned(outer) if supported else None
        documented(outer, release, supported)
        for backend in ["unix", "eio"]:
            with TmuxFixture(binary) as fixture:
                assert listed(fixture) == UNTOUCHED
                outlived(
                    fixture,
                    backend,
                    prints_to_client=number >= HOOK_PRINTS_TO_CLIENT,
                )
                outcome = "owned programs"
                if supported:
                    ran(fixture, backend)
                    outlived(fixture, backend, cut=True)
                    lines = (
                        EXPECTED
                        + shared(fixture, backend, "respawned", respawned(hides_closed))
                        + (
                            shared(fixture, backend, "emptied", emptied(hides_emptied))
                            if hides_closed
                            else []
                        )
                        + shared(fixture, backend, "piped", PIPED)
                        + printed(fixture, backend)
                        + last(fixture, backend)
                        + shared(fixture, backend, "kept", KEPT)
                        + shared(fixture, backend, "hooked", HOOKED, hooks=SLOW_HOOK)
                        # Both backends wait and stop through one runner, and
                        # only Eio can cancel a start or a stop.
                        + (
                            shared(fixture, backend, "raced", RACED)
                            if backend == "unix"
                            else shared(
                                fixture,
                                backend,
                                "interrupted",
                                INTERRUPTED,
                                hooks=CREATED,
                                held=True,
                            )
                            + shared(
                                fixture, backend, "queued", QUEUED, hooks=SLOW_COMMAND
                            )
                            + shared(fixture, backend, "crowd", CROWD, timeout=60)
                            + shared(
                                fixture,
                                backend,
                                "limited",
                                LIMITED,
                                slow=0.03,
                                timeout=30,
                            )
                        )
                        # The same daemon, reported as the newest release refused.
                        + refused(
                            fixture,
                            backend,
                            str(standin),
                            BELOW_SINCE,
                            dict(
                                fixture.environment,
                                LIBTMUX_STANDIN_TMUX=fixture.binary,
                                LIBTMUX_STANDIN_VERSION=BELOW_SINCE,
                            ),
                        )
                    )
                else:
                    outcome += " refused"
                    lines = refused(
                        fixture, backend, fixture.binary, release, fixture.environment
                    )
                for line in lines:
                    print(f"{release} {backend}: {line}")
                print(f"PASS {release} {backend}: {outcome}")
        if gone_by is not None:
            # Nothing removes those windows but their own placeholders.
            while listed(outer) != UNTOUCHED:
                assert time.monotonic() < gone_by, listed(outer)
                time.sleep(0.02)
            print(f"PASS {release}: a window the caller never held closes by itself")
