#!/usr/bin/env python3
"""Console server: text written by programs reaches the screen through the
console server (the kernel only mirrors it to serial once the server runs).

Checks on screen dumps: the login/shell text is visible, a command's output
changes the screen, and `clear` empties it again. A dead console server would
leave the screen blank or frozen while the serial log looked fine.

Run after ./build.sh (needs KVM).
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import smoke_test as st
import subprocess

SHOT_DIR = os.path.join(st.REPO, "test", "automation", "logs")


def dump(name):
    """Screendump through the monitor; returns raw pixel bytes of the PPM."""
    path = os.path.join(SHOT_DIR, name)
    if os.path.exists(path):
        os.remove(path)
    st.mon_send([f"screendump {path}"])
    for _ in range(50):
        if os.path.exists(path) and os.path.getsize(path) > 1000:
            time.sleep(0.2)
            break
        time.sleep(0.1)
    data = open(path, "rb").read()
    # P6\n<w> <h>\n255\n then pixels
    parts = data.split(b"\n", 3)
    return parts[3]


def differing(a, b):
    n = min(len(a), len(b)) // 3
    return sum(1 for i in range(n) if a[3 * i:3 * i + 3] != b[3 * i:3 * i + 3])


def main():
    print("=" * 60)
    print(" NekkoOS console test")
    print("=" * 60)
    st.require(st.OVMF, "OVMF firmware")
    st.require(st.HDD, "disk image (hdd.img)")
    st.cleanup()
    os.makedirs(SHOT_DIR, exist_ok=True)

    res = st.Result()
    qemu = None
    try:
        with open(st.SERIAL_LOG, "wb"):
            pass
        qemu = subprocess.Popen(st.QEMU_ARGS, stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL)
        if not st.step_boot_to_login(res):
            st.die("OS did not reach login prompt within timeout")
        if not st.step_login(res):
            st.die("Login flow failed")
        serial = open(st.SERIAL_LOG, "rb").read().decode("latin-1", "replace")
        res.record("kernel handed the screen to the console server",
                   "Console server took over the screen" in serial)
        time.sleep(2)
        bg = bytes([0x11, 0x11, 0x11])

        def lit(px):
            n = len(px) // 3
            return sum(1 for i in range(n) if px[3 * i:3 * i + 3] != bg)

        a = dump("console-a.ppm")
        res.record("shell text is on screen", lit(a) > 500, f"{lit(a)} lit pixels")

        st.type_text("help\n")
        time.sleep(2)
        b = dump("console-b.ppm")
        res.record("command output reaches the screen", differing(a, b) > 500,
                   f"{differing(a, b)} pixels differ")

        st.type_text("clear\n")
        time.sleep(2)
        c = dump("console-c.ppm")
        res.record("clear empties the screen", lit(c) < lit(b) // 4 and lit(c) < 3000,
                   f"{lit(b)} -> {lit(c)} lit pixels")
    finally:
        try:
            st.archive_serial_log("console")
        except Exception as exc:
            print(f"[!] could not archive serial log: {exc}")
        if qemu and qemu.poll() is None:
            qemu.terminate()
            try:
                qemu.wait(timeout=5)
            except subprocess.TimeoutExpired:
                qemu.kill()
        st.cleanup()
    for name, status, detail in res.steps:
        print(f"  [{status}] {name} {detail}")
    print(f"\n  {res.passed}/{res.passed + res.failed} passed, {res.failed} failed")
    sys.exit(0 if res.failed == 0 else 1)


if __name__ == "__main__":
    main()
