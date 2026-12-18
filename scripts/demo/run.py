"""Launch both native targets. A physical device needs explicit --device and --address."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

BASE = Path(__file__).resolve().parents[2] / ".build" / "demo"
MAC = BASE / "ImageAll/Native/Products/Debug/ImageAll.app"
PRODUCTS = BASE / "ImageAllMobile/Native/Products"
BUNDLE = "com.gwlee.ImageAllMobile.Journey"


def sim(*args, env=None):
    return subprocess.check_output(["xcrun", "simctl", *args], text=True, env=env).strip()


def simulator():
    path = BASE / "simulator"
    if not path.exists():
        path.write_text(sim("create", "ImageAll Journey Demo", "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"))
    device = path.read_text().strip()
    sim("bootstatus", device, "-b")
    sim("install", device, str(PRODUCTS / "Debug-iphonesimulator/ImageAllMobile.app"))
    return device


def launch_phone(root, device, physical):
    session = json.loads((root / "session.json").read_text())
    prefix = "DEVICECTL_CHILD_" if physical else "SIMCTL_CHILD_"
    env = {**os.environ, prefix+"JOURNEY_PORT": str(session["phonePort"]),
           prefix+"JOURNEY_SESSION": root.name, prefix+"JOURNEY_KEY": session["phone"],
           prefix+"JOURNEY_ADDRESS": session["address"], prefix+"JOURNEY_PIN": session["pin"]}
    if physical:
        subprocess.run(["xcrun", "devicectl", "device", "process", "launch", "--device", device,
                        "--terminate-existing", BUNDLE], env=env, check=True)
    else:
        sim("launch", "--terminate-running-process", device, BUNDLE, env=env)
        subprocess.run(["open", "-a", "Simulator", "--args", "-CurrentDeviceUDID", device], check=True)


def launch_mac(root):
    return subprocess.Popen(["open", "-n", "-W", "--env", "JOURNEY_ROOT="+str(root), str(MAC)])


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--resume", help="合成目录名称，如 journey-abcdefgh")
    parser.add_argument("--device")
    parser.add_argument("--address")
    args = parser.parse_args()
    if bool(args.device) != bool(args.address):
        parser.error("真机需要设备 ID 及 Mac 私网地址")
    if args.device:
        subprocess.run(["xcrun", "devicectl", "device", "install", "app", "--device", args.device,
                        str(PRODUCTS / "Debug-iphoneos/ImageAllMobile.app")], check=True)
    device = args.device or simulator()
    host = subprocess.Popen([sys.executable, str(Path(__file__).with_name("host.py")),
                             args.address or "127.0.0.1", args.resume or ""],
                            stdout=subprocess.PIPE, text=True)
    try:
        path = host.stdout.readline().strip()
        if not path:
            sys.exit("合成服务启动失败")
        root = Path(path)
        print("合成图库", root, flush=True)
        launch_phone(root, device, bool(args.device))
        sys.exit(launch_mac(root).wait())
    finally:
        host.terminate()
        host.wait()
