from contextlib import contextmanager
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory
import uuid


def launch(*args):
    return subprocess.run(
        ["/bin/launchctl", *args], capture_output=True, text=True, timeout=10
    )


def absent(result, label):
    return result.returncode != 0 and f'Could not find service "{label}" in domain ' in result.stderr


def check(result):
    if result.returncode:
        raise RuntimeError(f"{result.args}: {result.returncode}: {result.stderr.strip()}")


def cleanup(job, label, plist, started):
    if not started:
        query = launch("print", job)
        if absent(query, label):
            return
        check(query)
        paths = [Path(line.split(" = ", 1)[1]).resolve() for line in query.stdout.splitlines()
                 if line.startswith("\tpath = ")]
        if paths != [plist.resolve()]:
            raise RuntimeError(f"Unconfirmed job owner {job}: {paths!r}")
    check(launch("bootout", "--wait", job))
    query = launch("print", job)
    if not absent(query, label):
        raise RuntimeError(f"Removal unconfirmed for {job}: {query.returncode} {query.stderr}")
    print(f"Removed {job}", flush=True)


@contextmanager
def defer_interrupts():
    mask = signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGTERM, signal.SIGINT})
    try:
        yield
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, mask)


def terminate(number, frame):
    raise SystemExit(f"Interrupted by {signal.Signals(number).name}")


@contextmanager
def service(domain, label, plist):
    previous = signal.signal(signal.SIGTERM, terminate)
    started = False
    try:
        with defer_interrupts():
            check(launch("bootstrap", domain, plist))
            started = True
        yield
    finally:
        try:
            with defer_interrupts():
                cleanup(f"{domain}/{label}", label, plist, started)
        finally:
            signal.signal(signal.SIGTERM, previous)


def run(directory, binary, consumer):
    print(f"Metal producer, {consumer} consumer", flush=True)
    label = "org.stardustxr.test.metal." + uuid.uuid4().hex
    domain = f"gui/{os.getuid()}"
    control = str(directory / "control")
    log = directory / "consumer.log"
    plist = directory / (label + ".plist")
    plist.write_bytes(plistlib.dumps({
        "Label": label,
        "ProgramArguments": [str(binary), consumer, label, control],
        "EnvironmentVariables": {
            key: os.environ[key] for key in ("VK_DRIVER_FILES", "VK_LAYER_PATH") if key in os.environ
        },
        "MachServices": {label: True},
        "StandardErrorPath": str(log),
    }))
    try:
        with service(domain, label, plist):
            subprocess.run([binary, "producer", label, control], check=True, timeout=40)
    finally:
        if log.exists():
            print(log.read_text(), file=sys.stderr, end="")


if __name__ == "__main__":
    with TemporaryDirectory(dir="/private/tmp") as build:
        binary = Path(build) / "exchange"
        source = Path(__file__).with_name("exchange.m")
        subprocess.run([
            "/usr/bin/xcrun", "clang", "-fobjc-arc", "-Wall", "-Wextra", "-Werror",
            "-framework", "Foundation", "-framework", "Metal", "-framework", "IOSurface",
            source, "-lvulkan", "-o", binary,
        ], check=True, timeout=60)
        for consumer in ("metal", "vulkan"):
            with TemporaryDirectory(dir="/private/tmp") as directory:
                run(Path(directory), binary, consumer)
