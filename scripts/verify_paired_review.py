"""Run the Debug companion against an isolated direct Mac XCTest, never a daily host."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import uuid


def sim(*args):
    return subprocess.check_output(["xcrun", "simctl", *args], text=True).strip()


def exercise(products, mobile, simulator, run, scratch, secure):
    bundle = "com.gwlee.ImageAllMobile"
    sim("bootstatus", simulator, "-b")
    sim("install", simulator, mobile)
    # Let the simulator accessibility service start before the short-lived offer is issued.
    subprocess.run(["axe", "describe-ui", "--udid", simulator], check=True,
                   timeout=25, stdout=subprocess.DEVNULL)
    phone = Path(sim("get_app_container", simulator, bundle, "data")) / "Documents" / run
    phone.mkdir(mode=0o700)
    app = products / "ImageAll.app/Contents"
    env = dict(os.environ, IMAGEALL_REVIEW_RUN=run, IMAGEALL_REVIEW_QR="1" if secure else "0", IMAGEALL_TEST_HOST_ISOLATION="1",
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

    def tap(label, by="--label"):
        time.sleep(0.55)
        # This ID is always returned by this run's simctl create. Never target the active device.
        subprocess.run(["axe", "tap", "--udid", simulator, by, label, "--wait-timeout", "8"],
                       check=True, timeout=15)

    def wait_for_receipt(text):
        for _ in range(12):
            time.sleep(0.5)
            tree = subprocess.check_output(["axe", "describe-ui", "--udid", simulator],
                                           text=True, timeout=8)
            if text in json.dumps(json.loads(tree), ensure_ascii=False):
                print("Observed", text, flush=True)
                return
        capture("missing-receipt")
        raise TimeoutError(text)

    def scroll_to(label):
        time.sleep(0.65)
        subprocess.run(["axe", "swipe", "--udid", simulator, "--start-x", "30", "--start-y", "680",
                        "--end-x", "30", "--end-y", "350", "--duration", "0.45",
                        "--until-label", label, "--max-swipes", "4"], check=True, timeout=12)

    def capture(phase):
        time.sleep(0.65)
        sim("io", simulator, "screenshot", scratch / (phase + ".png"))

    def back_to_library():
        time.sleep(0.65)
        subprocess.run(["axe", "swipe", "--udid", simulator, "--start-x", "1", "--start-y", "400",
                        "--end-x", "365", "--end-y", "400", "--duration", "0.45"], check=True, timeout=10)
        wait_for_receipt("待分享 1 项")

    local_detail = False
    try:
        offer = "camera.png" if secure else "offer.json"
        mac = wait_for(offer, roots)
        shutil.copyfile(mac / offer, phone / offer)
        (mac / offer).unlink()
        sim("addmedia", simulator, mac / (run + ".jpg"))
        launch("pair")
        if secure:
            wait_for("wrong-pin-rejected", [phone])
        wait_for("home", [phone])
        capture("home")
        tap("Mac 图库")
        if secure:
            tap("扫描 Mac 配对二维码")
        else:
            scroll_to("手动配对 JSON")
            tap("手动配对 JSON")
            scroll_to("使用配对 JSON")
            tap("使用配对 JSON")
        wait_for("paired", [phone])
        capture("library")
        tap("审核")
        tap("review-tag-海边", "--id")
        tap("预览 000-candidate.jpg")
        wait_for("preview", [phone])
        capture("preview")
        tap("完成")
        tap("选择 000-candidate.jpg")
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
        wait_for("reopened", [phone])
        tap("Mac 图库")
        wait_for("restored", [phone])
        tap("预览 000-candidate.jpg")
        wait_for("applied", [phone])
        scroll_to("海边，已接受")
        capture("applied")
        (mac / "applied").touch()
        wait_for("rejected", [mac])
        # Keep the same preview open. Only the authenticated event stream can notify the phone.
        wait_for("received", [phone])
        wait_for_receipt("海边，已拒绝")
        capture("live-correction")
        (mac / "received").touch()
        tap("完成")
        tap("此 iPhone")
        tap("选择照片访问权限")
        # SpringBoard exposes the label during presentation, before it accepts taps.
        time.sleep(2)
        tap("允许完全访问")
        wait_for("tile", [phone])
        local_detail = True
        tile = "local-photo-" + (phone / "tile").read_text()
        tap(tile, "--id")
        tap("新建标签并接受")
        time.sleep(0.9)
        subprocess.run(["axe", "type", "Opening", "--layout", "us", "--udid", simulator],
                       check=True, timeout=12)
        tap("创建并接受")
        wait_for_receipt("Opening，已接受")
        capture("local-tagged")
        tap("加入待分享范围")
        wait_for("selection", [phone])
        back_to_library()
        tap("待分享")
        capture("selection")
        tap("share.catalog", "--id")
        tap("本次附带最近 24 项的本机预览")
        tap("同步目录与整理信息到 Mac")
        wait_for_receipt("已分享预览 1 项")
        capture("shared")
        (mac / "shared").touch()
        wait_for("corrected", [mac])
        tap("同步目录与整理信息到 Mac")
        wait_for_receipt("Mac 标签回传 1 项")
        capture("corrected")
        tap("完成")
        back_to_library()
        tap(tile, "--id")
        wait_for_receipt("Opening，已拒绝")
        capture("local-corrected")
        (phone / "corrected").touch()
        wait_for("pulled", [phone])
        (mac / "pulled").touch()
        if host.wait(timeout=12) != 0:
            raise RuntimeError("Mac paired review test failed")
        print("Paired review passed. Synthetic screenshots in", scratch)
    except Exception:
        if local_detail:
            capture("failure")
            (scratch / "failure.json").write_bytes(subprocess.check_output(
                ["axe", "describe-ui", "--udid", simulator], timeout=8))
        raise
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
    parser.add_argument("--manual-json", action="store_true",
                        help="Exercise the Debug cleartext loopback fallback instead of the TLS pairing card")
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
    print("Evidence", scratch, flush=True)
    sim_id = sim("create", "ImageAll-Review-" + run, "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro", args.runtime)
    try:
        exercise(products, mobile, sim_id, run, scratch, not args.manual_json)
    finally:
        subprocess.run(["xcrun", "simctl", "shutdown", sim_id], stderr=subprocess.DEVNULL)
        sim("delete", sim_id)


if __name__ == "__main__":
    main()
