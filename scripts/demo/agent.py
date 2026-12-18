"""Read-only Agent client. Use only the port and grant copied from the Mac."""
import argparse
import base64
import json
import os
import subprocess
from pathlib import Path
import urllib.request
import urllib.error


def call(port, token, action, payload):
    req = urllib.request.Request(f"http://127.0.0.1:{port}/{action}", json.dumps(payload).encode(),
                                 {"Authorization": "Bearer "+token, "Content-Type": "application/json"})
    with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(req, timeout=10) as response:
        return json.load(response)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["query", "preview", "original", "selection"])
    parser.add_argument("--ref", action="append")
    parser.add_argument("--ask", help="仅向 DeepSeek 发送本次需求文字、日期及字段说明，可能计费")
    parser.add_argument("--month", type=int)
    parser.add_argument("--scene", choices=["scene.water", "scene.outdoor"])
    for name in ("latitude", "longitude", "radiusKm"):
        parser.add_argument("--"+name, type=float)
    parser.add_argument("--year", type=int, help="默认本地当前拍摄年份")
    for key in ("country", "place", "tag", "format"):
        parser.add_argument("--"+key)
    parser.add_argument("--kind", choices=["photo", "video"])
    parser.add_argument("--minSeconds", type=float)
    parser.add_argument("--maxSeconds", type=float)
    args = vars(parser.parse_args())
    action, refs = args.pop("action"), args.pop("ref")
    question = args.pop("ask")
    if question is not None and (action != "query" or refs or any(v is not None for v in args.values())):
        parser.error("--ask 仅用于独立自然语言查询")
    grant = os.environ.get("IMAGEALL_GRANT", "")
    if ":" not in grant:
        parser.error("请先在 Mac 复制本次授权并设置 IMAGEALL_GRANT")
    port, token = grant.split(":", 1)
    try:
        if question is not None:
            call(int(port), token, "access", {})
            tool = Path(__file__).resolve().parents[2] / ".build/demo/interpret"
            if not tool.is_file():
                parser.error("请先运行 scripts/demo/build.sh mac")
            env = {k: v for k, v in os.environ.items() if k in ("ACS_DeepSeek", "acs_deepseek", "HOME", "TMPDIR", "LANG", "TZ")}
            proc = subprocess.run([str(tool)], input=question, text=True, capture_output=True, env=env)
            if proc.returncode:
                parser.error(proc.stderr.strip() or "无法解析取材条件")
            args = json.loads(proc.stdout)
        if action in ("query", "selection"):
            result = call(int(port), token, action, {k: v for k, v in args.items() if v is not None})
            print(json.dumps(result, ensure_ascii=False, indent=2))
        else:
            if not refs:
                refs = call(int(port), token, "selection", {})["refs"]
                if not refs:
                    parser.error("请先在 Mac 勾选素材并更新授权")
            base = Path(__file__).resolve().parents[2] / ".build" / "demo" / "deliveries"
            for ref in refs:
                result = call(int(port), token, action, {"id": ref})
                base.mkdir(mode=0o700, exist_ok=True)
                if len(ref) != 24 or not ref.isalnum() or result["format"] not in ("jpg", "mp4"):
                    parser.error("无效素材")
                path = base / f"{action}-{ref}.{result['format']}"
                with path.open("xb") as output:
                    output.write(base64.b64decode(result["data"], validate=True))
                print(path)
    except urllib.error.HTTPError as error:
        parser.error(f"{error.code} {json.load(error)['error']}")
    except FileExistsError:
        parser.error("同名副本已交付，未覆盖")


if __name__ == "__main__":
    main()
