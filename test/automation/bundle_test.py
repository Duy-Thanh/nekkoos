#!/usr/bin/env python3
"""Boot bundle: the loader hands the first servers to the kernel in RAM.

  1. A normal boot reports the bundle verified and reaches the login prompt.
  2. A bundle with one byte changed on disk must stop the boot: the kernel
     checks it against the digest inside the signed kernel image.

Run after ./build.sh (needs KVM, mtools).
"""
import os
import shutil
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import smoke_test as st


def boot(args):
    with open(st.SERIAL_LOG, "wb"):
        pass
    return subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def stop(proc):
    if proc and proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
    st.cleanup()


def main():
    print("=" * 60)
    print(" NekkoOS boot bundle test")
    print("=" * 60)
    st.require(st.OVMF, "OVMF firmware")
    st.require(st.HDD, "disk image (hdd.img)")
    st.cleanup()
    res = st.Result()
    proc = None
    tmp = tempfile.mkdtemp(prefix="nekko-bundle-")
    try:
        proc = boot(st.QEMU_ARGS)
        booted = st.step_boot_to_login(res)
        log = st.read_serial_log()
        res.record("untouched bundle: verified and boots",
                   booted and "Boot bundle verified" in log,
                   "" if booted else log[-300:])
        st.archive_serial_log("bundle-good")
        stop(proc)

        bad = os.path.join(tmp, "hdd.img")
        shutil.copyfile(st.HDD, bad)
        blob = os.path.join(tmp, "BUNDLE.BIN")
        subprocess.run(["mcopy", "-n", "-i", bad, "::/BUNDLE.BIN", blob], check=True)
        data = bytearray(open(blob, "rb").read())
        data[len(data) // 2] ^= 0xFF               # one flipped byte inside a server
        open(blob, "wb").write(data)
        subprocess.run(["mcopy", "-o", "-i", bad, blob, "::/BUNDLE.BIN"], check=True)

        args = [bad if a == st.HDD else a.replace(st.HDD, bad) for a in st.QEMU_ARGS]
        proc = boot(args)
        refused = st.wait_for(r"does not match the signed digest", timeout=90, window=400)
        time.sleep(3)
        log = st.read_serial_log()
        res.record("tampered bundle: boot is refused",
                   refused and "Username:" not in log,
                   "" if refused else log[-300:])
        st.archive_serial_log("bundle-bad")
    finally:
        stop(proc)
        shutil.rmtree(tmp, ignore_errors=True)
    print(f"\n  {res.passed}/{res.passed + res.failed} passed, {res.failed} failed")
    sys.exit(0 if res.failed == 0 else 1)


if __name__ == "__main__":
    main()
