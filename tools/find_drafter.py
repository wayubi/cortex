#!/usr/bin/env python3
"""List drafter files for a repo that ships none, best first: `<repo>\t<file>`.

Usage: find_drafter.py <hf-repo> <kind: mtp|dflash|eagle3|dspark>
Walks the repo's `base_model` chain (an abliterated or quantized repo points back
at the original) and, at the nearest level that has any, lists the `<kind>-*.gguf`
files of repos built from that base, most downloaded first.
"""
import json
import os
import re
import sys
import urllib.parse
import urllib.request

API = "https://huggingface.co/api/models"


def read(url):
    token = os.environ.get("HF_TOKEN")  # for gated repos
    headers = {"Authorization": "Bearer " + token} if token else {}
    with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=30) as r:
        return r.read()


def get(url):
    return json.loads(read(url))


def bases(repo):
    base = (get(f"{API}/{repo}").get("cardData") or {}).get("base_model") or []
    return [base] if isinstance(base, str) else base


def parents(repo):
    """bases(), but a base that is private or gone ends that branch instead of the whole search."""
    try:
        return bases(repo)
    except OSError:
        return []


def drafts(model, kind, nested=False):
    """The `<kind>-*.gguf` files in a repo's file list; with `nested`, those in folders too."""
    files = [s["rfilename"] for s in model.get("siblings", [])]
    name = (lambda f: f.split("/")[-1]) if nested else (lambda f: f)
    return sorted(f for f in files if name(f).lower().startswith(kind + "-") and f.endswith(".gguf"))


def shipped(repo, kind, nested=False):
    return drafts(get(f"{API}/{repo}"), kind, nested)


def linked(repo):
    """Models the card's text links: it often names the exact checkpoint (a QAT
    one, say) where `base_model` names only the family."""
    try:
        text = read(f"https://huggingface.co/{repo}/raw/main/README.md").decode("utf-8", "replace")
    except OSError:
        return []
    links = re.findall(r"huggingface\.co/([\w.-]+/[\w.-]*\w)", text)
    return [l for l in links if l.split("/")[0] not in ("collections", "datasets", "spaces", "blog", "docs")]


def qat(repo):
    """A quantization-aware checkpoint and its plain sibling need different drafters."""
    return "qat" in re.split(r"[^a-z0-9]+", repo.split("/")[-1].lower())


def find(repo, kind, nested=False):
    level, seen = list(dict.fromkeys(bases(repo) + linked(repo))), {repo}
    for _ in range(3):
        found = {}
        for base in level:
            query = urllib.parse.urlencode({"filter": "base_model:" + base, "search": "gguf",
                                            "sort": "downloads", "limit": 20, "full": "true"})
            try:
                models = get(f"{API}?{query}")
            except OSError:
                continue
            for m in models:
                files = drafts(m, kind, nested)
                if files and m["id"] != repo:
                    found[m["id"]] = ((qat(m["id"]) == qat(repo), m.get("downloads", 0)), files[0])
        if found:
            return [(r, f) for r, (_, f) in sorted(found.items(), key=lambda x: x[1][0], reverse=True)]
        seen.update(level)
        level = [b for base in level for b in parents(base) if b not in seen]
    return []


if __name__ == "__main__":
    try:
        for repo, file in find(*sys.argv[1:3])[:5]:
            print(f"{repo}\t{file}")
    except (OSError, ValueError) as e:
        sys.exit(f"Hugging Face lookup failed: {e}")
