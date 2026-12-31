"""Outer: programs started, awaited, stopped and removed through Unix and Eio."""

import json
import subprocess
from pathlib import Path

from support.tmux_fixture import TmuxFixture, test_tmux_binaries

build = Path(__file__).resolve().parents[1] / "_build/default/test"
peer = build / "program_peer.exe"
standin = build / "tmux_standin.exe"
BELOW_FLOOR = "3.3"
ARGUMENTS = ["a b", "$HOME", "", "semi;", ";", "#{pid}", "-x"]
EXPECTED = [
    "exits at once: exited 7",
    "stopped after exit: exited 7",
    "signals itself: signal 15",
    "literal arguments: exited 7",
    "final screen: stdout λ | stderr",
    "program alone: exited 7",
    "stopped while running: signal 15",
    "stopped again: signal 15",
    "waited after stop: signal 15",
    "stopped ignoring TERM: signal 9",
    "removed by another caller: no exit, nothing left to remove",
    "scope: pane removed on return and on exception",
    "stopped after cancelled wait: signal 15",
    "cancellation: program kept, scope removed",
    "cleanup: every program pane is gone, the session remains",
]
for binary in test_tmux_binaries():
    for backend in ["unix", "eio"]:
        with TmuxFixture(binary) as fixture:
            root = Path(fixture.directory.name)
            before = fixture.command(
                "list-panes", "-a", "-F", "#{session_name} #{pane_id} #{pane_dead}"
            ).stdout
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
                # A bound, not a target: the peer starts eleven programs, two of
                # them Python.
                timeout=10,
                check=False,
            )
            assert result.returncode == 0, (
                binary,
                backend,
                result.stdout,
                result.stderr,
            )
            assert result.stdout.decode().splitlines() == EXPECTED, result.stdout
            assert json.loads((root / "argv.json").read_text()) == {
                "argv": [str(script), *ARGUMENTS],
                "cwd": str(root),
            }
            assert json.loads((root / "single.json").read_text())["argv"] == [
                str(script)
            ]
            assert (
                fixture.command(
                    "list-panes", "-a", "-F", "#{session_name} #{pane_id} #{pane_dead}"
                ).stdout
                == before
                == b"fixture %0 0\n"
            )
            assert fixture.command("list-clients").stdout == b""
            # The same daemon, reported as the newest release below the floor.
            refused = subprocess.run(
                [str(peer), str(standin), str(fixture.socket), backend, "refused", ""],
                env=dict(
                    fixture.environment,
                    LIBTMUX_STANDIN_TMUX=fixture.binary,
                    LIBTMUX_STANDIN_VERSION=BELOW_FLOOR,
                ),
                capture_output=True,
                timeout=10,
                check=False,
            )
            assert refused.returncode == 0, (binary, backend, refused.stderr)
            below = f"refused at connection: tmux {BELOW_FLOOR}"
            assert refused.stdout.decode().splitlines() == [below], refused.stdout
            assert (
                fixture.command(
                    "list-panes", "-a", "-F", "#{session_name} #{pane_id} #{pane_dead}"
                ).stdout
                == before
            )
            assert fixture.command("list-clients").stdout == b""
            release = fixture.command("-V").stdout.decode().split()[-1]
            for line in [*EXPECTED, below]:
                print(f"{release} {backend}: {line}")
            print(f"PASS {release} {backend}: owned programs")
