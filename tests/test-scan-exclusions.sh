#!/bin/bash
# T96：原碼掃描（SAST）排除清單在各工具設定檔與 SECURITY.md 一致；排除的路徑真的存在；產品原碼絕不被排除；
# 這些設定檔不進 Docker 映像。清單寫在好幾個檔，改一處忘了另一處就會在這裡變紅。
#   tests/test-scan-exclusions.sh   （本機在專案根目錄跑時檢查 github/；在公開 repo 跑時檢查 repo 根目錄）
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
[ -d "$ROOT/github" ] && ROOT="$ROOT/github"
python3 - "$ROOT" <<'PY'
import os, re, sys
root = sys.argv[1]
# 唯一的清單（改這裡，再改各設定檔與 SECURITY.md）
EXCLUDED = ["tests", "assets/vendor", "lib/fonts", "docs", "tools"]
NEVER = ["lib", "lang", "webhooks", "assets", "assets/style.css", "jibri-recordings-api", "keycloak",
         "Dockerfile", "dot.htaccess", ".github/workflows", "config.php", "meeting.php"]
CONFIGS = ["sonar-project.properties", ".semgrepignore", ".snyk", ".gitattributes"]
P = F = 0
def chk(name, cond, detail=""):
    global P, F
    print(("  ok   " if cond else "  FAIL ") + name + ("" if cond else f" {detail}"))
    if cond: P += 1
    else: F += 1
def read(n): return open(os.path.join(root, n), encoding="utf-8").read()
def norm(p): return p.strip().rstrip("/").removesuffix("/**").rstrip("/")
def sonar():
    t = read("sonar-project.properties").replace("\\\n", "")
    m = re.search(r"^sonar\.exclusions=(.+)$", t, re.M)
    return [x for x in (m.group(1).split(",") if m else []) if x.strip()]
def semgrep(): return [l for l in read(".semgrepignore").splitlines() if l.strip() and not l.strip().startswith("#")]
def snyk(): return [l.strip()[2:] for l in read(".snyk").splitlines() if l.strip().startswith("- ")]
def gitattr(): return [l.split()[0] for l in read(".gitattributes").splitlines() if "linguist-vendored" in l or "linguist-documentation" in l]
def covers(ex, p): return p == ex or p.startswith(ex + "/")
for name, fn, want in [("sonar-project.properties", sonar, EXCLUDED), (".semgrepignore", semgrep, EXCLUDED),
                       (".snyk", snyk, EXCLUDED), (".gitattributes", gitattr, ["assets/vendor", "lib/fonts", "docs"])]:
    got = {norm(x) for x in fn()}
    chk(f"{name} 列出完整排除清單", set(want) <= got, f"少了 {sorted(set(want) - got)}")
    chk(f"{name} 沒有清單以外的排除", got <= set(EXCLUDED), f"多了 {sorted(got - set(EXCLUDED))}")
    bad = [p for p in NEVER for ex in got if covers(ex, p)]
    chk(f"{name} 沒有排除產品原碼", not bad, str(bad))
sp = read("sonar-project.properties")
chk("sonar 標明測試碼（sonar.tests=tests）", re.search(r"^sonar\.tests=tests$", sp, re.M) is not None and "sonar.test.inclusions=tests/**" in sp)
for ex in EXCLUDED:
    chk(f"排除的路徑存在：{ex}/", os.path.isdir(os.path.join(root, ex)))
for p in NEVER:
    chk(f"產品原碼路徑存在：{p}", os.path.exists(os.path.join(root, p)))
sec = read("SECURITY.md")
i, j = sec.find("## Source code scanning scope"), sec.find("## Software Bill of Materials")
part = sec[i:j] if 0 <= i < j else ""
chk("SECURITY.md 有「Source code scanning scope」一節與中文版", bool(part) and "### 原碼掃描範圍（中文）" in part)
for ex in EXCLUDED:
    chk(f"SECURITY.md 英文表與中文版都列了 {ex}/", part.count(f"`{ex}/`") >= 2, f"出現 {part.count(f'`{ex}/`')} 次")
for c in CONFIGS:
    chk(f"SECURITY.md 提到 {c}", f"`{c}`" in part)
di = [l.strip() for l in read(".dockerignore").splitlines()]
for c in CONFIGS:
    chk(f"{c} 不進 Docker 映像（.dockerignore）", c in di)
print(f"SCAN-EXCLUSIONS: {P} passed, {F} failed")
sys.exit(1 if F else 0)
PY
