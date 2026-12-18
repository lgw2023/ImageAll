"""Run the Debug companion against an isolated direct Mac XCTest, never a daily host."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import uuid


def sim(*args):
    return subprocess.check_output(["xcrun", "simctl", *args], text=True).strip()


def exercise(products, mobile, simulator, run, scratch):
    bundle = "com.gwlee.ImageAllMobile"
    sim("bootstatus", simulator, "-b")
    sim("install", simulator, mobile)
    phone = Path(sim("get_app_container", simulator, bundle, "data")) / "Documents" / run
    phone.mkdir(mode=0o700)
    app = products / "ImageAll.app/Contents"
    env = dict(os.environ, IMAGEALL_REVIEW_RUN=run, IMAGEALL_TEST_HOST_ISOLATION="1",
               HOME=str(scratch), CFFIXED_USER_HOME=str(scratch), TMPDIR=str(scratch) + "/",
               DYLD_INSERT_LIBRARIES=str(app / "MacOS/ImageAll.debug.dylib"),
               DYLD_FRAMEWORK_PATH=f"{products}:{app}/Frameworks", DYLD_LIBRARY_PATH=str(products))
    executable = subprocess.check_output(["xcrun", "--find", "xctest"], text=True).strip()
    host = subprocess.Popen([executable, "-XCTest",
                             "ImageAllTests.RemoteHTTPServerTests/testCompanionOfflineReviewAcrossProcesses",
                             app / "PlugIns/ImageAllTests.xctest"], env=env)
    roots = [d / ("ImageAll-ReviewPair-" + run) for d in (scratch, Path(tempfile.gettempdir()))]

    def wait_for(name, dirs):
        start = time.monotonic()
        while time.monotonic() - start < 35:
            for directory in dirs:
                if (directory / name).is_file():
                    print("Observed", name, flush=True)
                    return directory
            if (phone / "failure").exists():
                raise RuntimeError((phone / "failure").read_text()[:350])
            if host.poll() is not None:
                raise RuntimeError("XCTest exited before " + name)
            time.sleep(0.1)
        raise TimeoutError(name)

    def launch(phase):
        print(sim("launch", simulator, bundle, "--paired-review-probe", run, phase), flush=True)

    def tap(label):
        # This ID is always returned by this run's simctl create. Never target the active device.
        subprocess.run(["axe", "tap", "--udid", simulator, "--label", label, "--wait-timeout", "8"],
                       check=True, timeout=15)

    def capture(phase):
        time.sleep(0.65)
        sim("io", simulator, "screenshot", scratch / (phase + ".png"))

    try:
        mac = wait_for("offer.json", roots)
        shutil.copyfile(mac / "offer.json", phone / "offer.json")
        sim("addmedia", simulator, mac / (run + ".jpg"))
        launch("pair")
        wait_for("loaded", [phone])
        capture("loaded")
        (mac / "loaded").touch()
        wait_for("disconnected", [phone])
        capture("offline")
        tap("接受")
        wait_for("queued", [phone])
        capture("queued")
        sim("terminate", simulator, bundle)
        (mac / "queued").touch()
        wait_for("restart", [mac])
        launch("restart")
        wait_for("applied", [phone])
        capture("applied")
        (mac / "applied").touch()
        wait_for("rejected", [mac])
        (phone / "rejected").touch()
        wait_for("received", [phone])
        (mac / "received").touch()
        # SpringBoard exposes the label during presentation, before it accepts taps.
        time.sleep(2)
        tap("允许完全访问")
        wait_for("shared", [phone])
        (mac / "shared").touch()
        wait_for("corrected", [mac])
        (phone / "corrected").touch()
        wait_for("pulled", [phone])
        (mac / "pulled").touch()
        if host.wait(timeout=12) != 0:
            raise RuntimeError("Mac paired review test failed")
        print("Paired review passed. Synthetic screenshots in", scratch)
    finally:
        if host.poll() is None:
            for root in roots:
                if root.is_dir():
                    (root / "abort").touch()
            try:
                host.wait(timeout=5)
            except subprocess.TimeoutExpired:
                host.terminate()
                host.wait(timeout=5)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mac_debug", type=Path, help="Mac Build/Products/Debug from build-for-testing")
    parser.add_argument("simulator_app", type=Path, help="Debug-iphonesimulator/ImageAllMobile.app")
    parser.add_argument("--runtime", default="com.apple.CoreSimulator.SimRuntime.iOS-26-5")
    args = parser.parse_args()
    products = args.mac_debug.resolve()
    mobile = args.simulator_app.resolve()
    if (not (products / "ImageAll.app/Contents/PlugIns/ImageAllTests.xctest").is_dir()
            or mobile.parent.name != "Debug-iphonesimulator" or mobile.name != "ImageAllMobile.app"
            or b"--paired-review-probe" not in (mobile / "ImageAllMobile.debug.dylib").read_bytes()):
        parser.error("Expected both Debug test products, including the simulator-only review probe")
    if not shutil.which("axe"):
        parser.error("AXe is required to accept the system prompt inside the disposable simulator")
    run = str(uuid.uuid4()).upper()
    scratch = Path(tempfile.mkdtemp(prefix="ImageAll-Paired-"))
    sim_id = sim("create", "ImageAll-Review-" + run, "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro", args.runtime)
    try:
        exercise(products, mobile, sim_id, run, scratch)
    finally:
        subprocess.run(["xcrun", "simctl", "shutdown", sim_id], stderr=subprocess.DEVNULL)
        sim("delete", sim_id)


if __name__ == "__main__":
    main()
