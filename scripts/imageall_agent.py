#!/usr/bin/env python3
"""Query the running ImageAll Mac workspace using its short-lived local grant."""
import argparse
import collections
import json
import os
import pathlib
import re
import socket
import sys
import tempfile


def request(action, *, directory=None, **fields):
    grant = os.environ.get("IMAGEALL_GRANT", "")
    if not re.fullmatch(r"[0-9]{1,5}\.[0-9A-F-]{72}", grant):
        raise ValueError("请在 ImageAll 的查找与取材中复制本次查询授权")
    with socket.create_connection(("127.0.0.1", int(grant.split(".")[0])), timeout=90) as sock:
        sock.sendall(json.dumps(dict(action=action, grant=grant, **fields)).encode() + b"\n")
        with sock.makefile("rb") as stream:
            response = json.loads(stream.readline())
            if response.get("error") == "cloud_only":
                raise ValueError("所选素材需要从 iCloud 获取，本次取材未下载。请在 Mac 核对。")
            if "error" in response:
                raise ValueError("未授权、查询条件无效、素材变化或本机不可用，请回到 ImageAll 核对")
            if directory is None:
                return response
            ext = response["extension"]
            if not re.fullmatch("[A-Za-z0-9]{1,12}", ext):
                raise ValueError("无效格式")
            remaining = response["bytes"]
            with tempfile.NamedTemporaryFile(dir=directory, suffix="." + ext, delete=False) as out:
                try:
                    while remaining > 0:
                        chunk = stream.read(min(remaining, 256 * 1024))
                        if not chunk:
                            raise ValueError("传输中断或授权已撤销")
                        out.write(chunk)
                        remaining -= len(chunk)
                except BaseException:
                    pathlib.Path(out.name).unlink(missing_ok=True)
                    raise
                return out.name


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="action", required=True)
    query = sub.add_parser("query", help="按拍摄日期和指定条件求交，缺省年份为当地今年")
    tags = sub.add_parser("tags", help="按拍摄日期统计已接受的标签，缺省年份为当地今年")
    for command in (query, tags):
        command.add_argument("--date", help="拍摄当日 YYYY-MM-DD（Mac 当地日期）")
        command.add_argument("--from", dest="startDate", help="起始拍摄日 YYYY-MM-DD，包含当天")
        command.add_argument("--to", dest="endDate", help="结束拍摄日 YYYY-MM-DD，包含当天")
        command.add_argument("--year", type=int)
        command.add_argument("--month", type=int)
    query.add_argument("--tag", help="个人标签名，和 --scene 同时指定时须两项都匹配")
    query.add_argument("--scene", help="标准场景代码，如 scene.water、scene.outdoor，或 tags 中的 scene 值")
    for key in ("place", "country", "format", "kind", "minSeconds", "maxSeconds"):
        query.add_argument("--" + key, type=float if key.endswith("Seconds") else str)
    sub.add_parser("selection")
    for name in ("preview", "delivery"):
        sub.add_parser(name).add_argument("directory", type=pathlib.Path, help="已有的输出目录")
    args = vars(parser.parse_args())
    action = args.pop("action")
    if action in ("query", "tags"):
        command = tags if action == "tags" else query
        day = args.pop("date")
        if day is not None:
            if args["startDate"] is not None or args["endDate"] is not None:
                command.error("--date 不能与 --from 或 --to 同用")
            args["startDate"] = args["endDate"] = day
        if args["startDate"] is not None or args["endDate"] is not None:
            if not args["startDate"] or not args["endDate"] or args["year"] is not None or args["month"] is not None:
                command.error("请同时指定 --from 和 --to，或单独使用 --date。不要再指定 --year 或 --month")
        result = request(action, filters={k: v for k, v in args.items() if v is not None})
        if action == "tags":
            print(json.dumps(result, ensure_ascii=False, indent=2))
            return
        days = collections.defaultdict(collections.Counter)
        stops = collections.defaultdict(collections.Counter)
        for item in result["matches"]:
            facts = item["facts"]
            if city := facts.get("nearbyCity"):
                stop = stops[(facts["capturedAt"][:10], city)]
                stop[facts["kind"]] += 1
                stop["pendingMatches"] += int(bool(facts["pending"]))
            if not facts["pending"]:
                days[(facts["capturedAt"][:10], facts.get("place"))][facts["kind"]] += 1
        result["inferredDays"] = [dict(date=day, place=place, **counts) for (day, place), counts in days.items()]
        result["possibleStops"] = [dict(date=day, nearbyCity=city, **counts) for (day, city), counts in stops.items()]
    else:
        result = request("selection")
        if action != "selection":
            if result["access"] != action:
                raise ValueError("请在 ImageAll 中单独允许该操作")
            result = [dict(ref=ref, path=request(action, ref=ref, **args)) for ref in result["refs"]]
    print(json.dumps(result, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError) as error:
        sys.exit(str(error))
