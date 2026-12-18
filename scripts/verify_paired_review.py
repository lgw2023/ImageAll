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


def exercise(products, mobile, simulator, run, scratch, secure, conflict):
    bundle = "com.gwlee.ImageAllMobile"
    sim("bootstatus", simulator, "-b")
    sim("install", simulator, mobile)
    video = scratch / (run + ".mp4")
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i",
                    "testsrc2=size=386x254:rate=12:duration=12",
                    "-vf", "drawbox=60:30:266:194:red:t=fill,drawbox=60:30:266:194:blue:t=fill:enable='gte(t,5)'",
                    "-c:v", "libx264", "-pix_fmt", "yuv420p", "-n", video], check=True, timeout=15)
    # Let the simulator accessibility service start before the short-lived offer is issued.
    subprocess.run(["axe", "describe-ui", "--udid", simulator], check=True,
                   timeout=25, stdout=subprocess.DEVNULL)
    phone = Path(sim("get_app_container", simulator, bundle, "data")) / "Documents" / run
    phone.mkdir(mode=0o700)
    app = products / "ImageAll.app/Contents"
    env = dict(os.environ, IMAGEALL_REVIEW_RUN=run, IMAGEALL_REVIEW_QR="1" if secure else "0", IMAGEALL_TEST_HOST_ISOLATION="1",
               IMAGEALL_REVIEW_CONFLICT="1" if conflict else "0",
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
        # The Mac learns from the synthetic folder in its library window before pairing.
        timeout = 75 if name in ("camera.png", "offer.json") else 35
        while time.monotonic() - start < timeout:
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
        instance = sim("launch", simulator, bundle, "--paired-review-probe", run, phase)
        print(instance, flush=True)
        return instance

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

    def check_playback():
        # Sample the rendered player, not its cover, URL or play state.
        for phase, channel in (("movie-red", 0), ("movie-blue", 2)):
            for _ in range(8):
                capture(phase)
                rgb = subprocess.check_output([
                    "ffmpeg", "-v", "error", "-nostdin", "-i", scratch / (phase + ".png"),
                    "-vf", "crop=iw/3:ih/12:iw/3:ih*0.52,scale=1:1", "-pix_fmt", "rgb24",
                    "-f", "rawvideo", "-"], timeout=8)
                if rgb[channel] > max(rgb[1], rgb[2 - channel]) + 60:
                    print("Observed", phase, list(rgb), flush=True)
                    break
            else:
                raise AssertionError(f"Missing playback frame {phase}, last RGB {list(rgb)}")

    def back_to_library(count=1):
        time.sleep(0.65)
        subprocess.run(["axe", "swipe", "--udid", simulator, "--start-x", "1", "--start-y", "400",
                        "--end-x", "365", "--end-y", "400", "--duration", "0.45"], check=True, timeout=10)
        wait_for_receipt(f"待分享 {count} 项")

    local_detail = False
    try:
        offer = "camera.png" if secure else "offer.json"
        mac = wait_for(offer, roots)
        shutil.copyfile(mac / offer, phone / offer)
        (mac / offer).unlink()
        sim("addmedia", simulator, mac / (run + ".jpg"), video)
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
        instance = launch("conflict" if conflict else "restart")
        wait_for("reopened", [phone])
        tap("Mac 图库")
        if conflict:
            wait_for("conflict", [phone])
            tap("审核")
            tap("offline-reviews", "--id")
            wait_for_receipt("与 Mac 冲突，已停止重试")
            wait_for_receipt("接受（未同步）")
            tap("核对 Mac 记录")
            wait_for_receipt("000-candidate.jpg")
            wait_for_receipt("已拒绝")
            capture("checked-conflict")
            tap("移除本机记录")
            wait_for_receipt("「000-candidate.jpg」的「海边」决定")
            tap("取消")
            wait_for_receipt("重新核对")
            tap("移除本机记录")
            tap("确认移除")
            wait_for("discarded", [phone])
            wait_for_receipt("Mac 上的标签未变")
            capture("discarded")
            (mac / "discarded").touch()
            if host.wait(timeout=12) != 0:
                raise RuntimeError("Mac conflict verification failed")
            print("Paired conflict passed. Synthetic screenshots in", scratch)
            return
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
        local_detail = True
        tap("选择照片访问权限")
        wait_for_receipt("允许完全访问")
        # SpringBoard exposes the label during presentation, before it accepts taps.
        time.sleep(2)
        tap("允许完全访问")
        wait_for("tile", [phone])
        tap("local-photo-" + (phone / "video").read_text(), "--id")
        wait_for_receipt("386 × 254")
        wait_for_receipt("0:12")
        capture("movie-detail")
        tap("播放本机视频")
        wait_for_receipt("视频播放")
        check_playback()
        subprocess.run(["axe", "button", "home", "--udid", simulator], check=True, timeout=10)
        time.sleep(1.5)
        if launch("restart") != instance:
            raise RuntimeError("Video test unexpectedly relaunched the app")
        wait_for_receipt("重新播放")
        capture("movie-stopped")
        tap("完成")
        tap("加入待分享范围")
        back_to_library(count=1)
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
        back_to_library(count=2)
        tap("标签与集合")
        tap("查看已接受标签“Opening”的项目")
        wait_for_receipt("标签 · Opening")
        wait_for_receipt("已载入 1 项")
        wait_for_receipt(tile)
        capture("tag-matches")
        tap("视频")
        wait_for_receipt("没有匹配的照片或视频")
        wait_for_receipt("标签 · Opening")
        tap("照片")
        wait_for_receipt(tile)
        wait_for_receipt("已载入 1 项")
        tap("待分享")
        capture("selection")
        tap("share.catalog", "--id")
        tap("手选本次预览")
        tap("share-preview-" + (phone / "tile").read_text(), "--id")
        wait_for_receipt("已选预览 1 / 24")
        capture("picked-preview")
        tap("使用所选预览")
        wait_for_receipt("本次仅附带手选的 1 项预览")
        tap("同步目录与整理信息到 Mac")
        wait_for_receipt("已分享预览 1 项")
        capture("shared")
        (mac / "shared").touch()
        wait_for("corrected", [mac])
        tap("同步目录与整理信息到 Mac")
        wait_for_receipt("Mac 标签回传 1 项")
        capture("corrected")
        tap("完成")
        back_to_library(count=2)
        wait_for_receipt("标签 · Opening")
        wait_for_receipt("没有匹配的照片或视频")
        wait_for_receipt("已载入 0 项")
        capture("tag-corrected")
        tap("清除筛选")
        tap(tile, "--id")
        wait_for_receipt("Opening，已拒绝")
        capture("local-corrected")
        (phone / "corrected").touch()
        wait_for("pulled", [phone])
        (mac / "pulled").touch()
        if host.wait(timeout=12) != 0:
            raise RuntimeError("Mac paired review test failed")
        # Exercise the system favorite on this run's disposable photo only, after sync has ended.
        scroll_to("收藏到 Photos")
        tap("收藏到 Photos")
        wait_for_receipt("Photos 回读与本机收藏目标一致")
        back_to_library(count=2)
        tap("只看 Photos 收藏")
        wait_for_receipt("Photos 收藏")
        wait_for_receipt("已载入 1 项")
        wait_for_receipt(tile)
        capture("favorites")
        tap("视频")
        wait_for_receipt("没有匹配的照片或视频")
        tap("只看 Photos 收藏")
        wait_for_receipt("local-photo-" + (phone / "video").read_text())
        capture("videos")
        tap("全部")
        tap("只看 Photos 收藏")
        wait_for_receipt(tile)
        tap(tile, "--id")
        scroll_to("取消 Photos 收藏")
        tap("取消 Photos 收藏")
        wait_for_receipt("Photos 观测, 未收藏")
        wait_for_receipt("Photos 回读与本机收藏目标一致")
        back_to_library(count=2)
        wait_for_receipt("没有匹配的照片或视频")
        tap("清除筛选")
        wait_for_receipt(tile)
        wait_for_receipt("待分享 2 项")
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
    parser.add_argument("--conflict", action="store_true",
                        help="Reject the suggestion on Mac before reconnecting and verify conflict resolution")
    args = parser.parse_args()
    products = args.mac_debug.resolve()
    mobile = args.simulator_app.resolve()
    if (not (products / "ImageAll.app/Contents/PlugIns/ImageAllTests.xctest").is_dir()
            or mobile.parent.name != "Debug-iphonesimulator" or mobile.name != "ImageAllMobile.app"
            or b"--paired-review-probe" not in (mobile / "ImageAllMobile.debug.dylib").read_bytes()):
        parser.error("Expected both Debug test products, including the simulator-only review probe")
    if not shutil.which("axe"):
        parser.error("AXe is required to accept the system prompt inside the disposable simulator")
    if not shutil.which("ffmpeg"):
        parser.error("FFmpeg is required to generate the silent test movie and check displayed frames")
    run = str(uuid.uuid4()).upper()
    scratch = Path(tempfile.mkdtemp(prefix="ImageAll-Paired-"))
    print("Evidence", scratch, flush=True)
    sim_id = sim("create", "ImageAll-Review-" + run, "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro", args.runtime)
    try:
        exercise(products, mobile, sim_id, run, scratch, not args.manual_json, args.conflict)
    finally:
        subprocess.run(["xcrun", "simctl", "shutdown", sim_id], stderr=subprocess.DEVNULL)
        sim("delete", sim_id)


if __name__ == "__main__":
    main()
