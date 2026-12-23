import os
from pathlib import Path
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import run


def interrupt(directory, operation):
    launch = run.launch

    def interrupted(*args):
        result = launch(*args)
        if args[0] == operation:
            run.check(result)
            signal.raise_signal(signal.SIGTERM)
        return result

    with patch.object(run, "launch", interrupted):
        run.run(directory, Path("/usr/bin/true"), "vulkan")


class ServiceCleanup(unittest.TestCase):
    def test_interrupted(self):
        for operation in ("bootstrap", "bootout"):
            with self.subTest(operation=operation), TemporaryDirectory(dir="/private/tmp") as temporary:
                directory = Path(temporary)
                result = subprocess.run(
                    [sys.executable, __file__, temporary, operation],
                    capture_output=True, text=True, timeout=60,
                )
                plist, = directory.glob("*.plist")
                label = plist.stem
                job = f"gui/{os.getuid()}/{label}"
                query = run.launch("print", job)
                if not run.absent(query, label):
                    run.check(query)
                    self.assertIn(f"\tpath = {plist}\n", query.stdout)
                    run.check(run.launch("bootout", "--wait", job))
                    self.fail(f"{operation} interruption leaked {job}")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Interrupted by SIGTERM", result.stderr)
                self.assertIn(f"Removed {job}", result.stdout)


if __name__ == "__main__":
    if len(sys.argv) == 3:
        interrupt(Path(sys.argv[1]), sys.argv[2])
    else:
        unittest.main()
