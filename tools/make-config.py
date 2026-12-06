#!/usr/bin/env python3
"""Import the UGOS browser session and resolve an optional UGREENlink alias."""

import argparse
import json
import os
from pathlib import Path
import re
import shlex
from urllib.parse import urlsplit
from urllib.request import Request, urlopen


SESSION_HEADERS = {
    "client-id", "client-version", "client-version-str", "ug-agent",
    "x-ugreen-security-key", "x-ugreen-token",
}


def import_headers(path):
    raw = path.read_text(encoding="utf-8-sig").strip()
    if raw.startswith("curl "):
        raw = re.sub(r"(?:\\|\^)\r?\n", " ", raw)
        if re.search(r'(?:^|\s)\^"', raw):
            raw = re.sub(r"\^(.)", r"\1", raw)
        arguments = shlex.split(raw)
        lines = [arguments[i + 1] for i, value in enumerate(arguments[:-1])
                 if value in ("-H", "--header")]
    else:
        lines = raw.splitlines()
    headers = {}
    for line in lines:
        name, separator, value = line.partition(":")
        name, value = name.strip().lower(), value.strip()
        if separator and name in SESSION_HEADERS:
            headers[name] = value
    if any(not headers.get(name) for name in ("x-ugreen-token", "x-ugreen-security-key")):
        raise ValueError("请提供已成功的阅读请求，其中应有 X-Ugreen-Token 和 X-Ugreen-Security-Key。")
    return headers


def resolve_alias(identifier):
    parsed = urlsplit(identifier if "://" in identifier else "https://" + identifier)
    host = parsed.hostname or ""
    if re.fullmatch(r"[a-z0-9-]+\.[a-z0-9-]+\.ug\.link", host):
        return "https://" + host
    match = re.fullmatch(r"([a-z0-9-]+)(?:\.ug\.link)?", host)
    if not match or match[1] == "www":
        raise ValueError("请指定专属 UGREENlink 地址或 ID。")
    alias = match[1]
    request = Request("https://api.ugnas.com/api/p2p/v2/ta/nodeInfo/byAlias",
                      data=json.dumps({"alias": alias}).encode(),
                      headers={"Content-Type": "application/json", "lang": "zh-CN"})
    with urlopen(request, timeout=8) as response:
        result = json.load(response)
    data = result.get("data") or {}
    domain = data.get("relayDomain", "")
    if result.get("code") != 200 or data.get("alias") != alias or not re.fullmatch(r"[a-z0-9-]+\.ug\.link", domain):
        raise ValueError("UGREENlink 未返回有效的中继地址。")
    return f"https://{alias}.{domain}"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--session", type=Path, required=True)
    parser.add_argument("--profile", required=True, help="Stable name for this NAS account")
    parser.add_argument("--lan")
    parser.add_argument("--lan-sha256")
    parser.add_argument("--ugreenlink")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    endpoints = []
    if args.ugreenlink:
        endpoints.append({"origin": resolve_alias(args.ugreenlink)})
    if args.lan:
        endpoint = {"origin": args.lan.rstrip("/")}
        if args.lan_sha256:
            endpoint["sha256"] = args.lan_sha256
        endpoints.append(endpoint)
    if not endpoints:
        parser.error("需要 --lan 或 --ugreenlink。")
    config = {"profile": args.profile, "endpoints": endpoints, "headers": import_headers(args.session)}
    temporary = args.output.with_name(args.output.name + ".tmp")
    with os.fdopen(os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as output:
        json.dump(config, output, indent=2)
        output.write("\n")
    temporary.replace(args.output)
    print("配置已生成，入口为 " + "，".join(entry["origin"] for entry in endpoints))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError) as error:
        raise SystemExit(str(error)) from None
