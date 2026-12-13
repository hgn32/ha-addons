#!/usr/bin/env bash
# nginx-gateway の nginx を上流の安定版に自動で追従させるための処理。
# .github/workflows/nginx-auto-release.yaml から呼ぶ。リポジトリのルートで実行すること。
#
#   check            上流の最新安定版と Dockerfile のピンを比べる
#   busy <版>        別ブランチがすでにその版へ上げる作業をしていないか調べる
#   prepare <版>     tarball の PGP 署名を確かめ、Dockerfile・config.json・CHANGELOG.md を書き換える
#   verify-pin       今のピンの tarball を取り直し、署名とハッシュが一致するか確かめる（動作確認用）
#
# 結果は GITHUB_OUTPUT（無ければ標準出力）に key=value で書く。
set -euo pipefail

APP=nginx-gateway
DOCKERFILE="${APP}/Dockerfile"
CONFIG="${APP}/config.json"
CHANGELOG="${APP}/CHANGELOG.md"
MANIFEST=.github/upstream-checks.yaml
KEYS=.github/nginx-signing-keys.asc
UPSTREAM_GIT=https://github.com/nginx/nginx
DOWNLOAD=https://nginx.org/download

# 署名を受け入れる鍵（https://nginx.org/en/pgp_keys.html の開発者鍵）。
# 鍵の本体は .github/nginx-signing-keys.asc。指紋は nginx.org の鍵ファイルと
# keyserver.ubuntu.com の両方で一致することを確認した（2026-12-13）。
# sai.key は鍵サーバーで照合できなかったので入れていない。
# ここに無い鍵で署名された版は自動では出さず、失敗として Issue で知らせる。
declare -A SIGNERS=(
  [43387825DDB1BB97EC36BA5D007C8D7C15D87369]="nginx.org/keys/arut.key・Roman Arutyunyan"
  [D6786CE303D9A9022998DC6CC8464D549AF75C0A]="nginx.org/keys/pluknet.key・Sergey Kandaurov"
  [7338973069ED3F443F4D37DFA64FD5B17ADB39A8]="nginx.org/keys/sb.key・Sergey Budnevitch"
  [13C82A63B603576156E30A4EA0EA981B66B0D967]="nginx.org/keys/thresh.key・Konstantin Pavlov"
)

out() { echo "$1=$2" >> "${GITHUB_OUTPUT:-/dev/stdout}"; }
die() { echo "::error::$*" >&2; exit 1; }

pin_version() { grep -oP 'NGINX_VERSION=\K\S+' "${DOCKERFILE}" | head -1; }
pin_sha() { grep -oP 'NGINX_SHA256=\K[0-9a-f]{64}' "${DOCKERFILE}" | head -1; }

# upstream-checks.yaml の nginx-gateway/nginx の定義（追う系列の tag_regex と hold）を使う
manifest_field() {
  python3 - "$MANIFEST" "$1" <<'PY'
import sys, yaml
manifest, field = sys.argv[1], sys.argv[2]
for c in yaml.safe_load(open(manifest))["checks"]:
    if c.get("app") == "nginx-gateway" and c.get("id") == "nginx":
        print(c.get(field) or "")
        break
else:
    sys.exit("nginx-gateway/nginx not found in " + manifest)
PY
}

ver_gt() {  # $1 > $2 なら真
  [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -1)" == "$1" ]]
}

cmd_check() {
  local regex hold latest pin
  regex=$(manifest_field tag_regex)
  hold=$(manifest_field hold)
  [[ -n "${regex}" ]] || die "tag_regex is empty in ${MANIFEST}"
  latest=$(git ls-remote --tags --refs "${UPSTREAM_GIT}" \
    | awk '{sub("refs/tags/", "", $2); print $2}' \
    | python3 -c 'import re,sys; r=re.compile(sys.argv[1]); [print(m.group(1)) for l in sys.stdin if (m:=r.match(l.strip()))]' "${regex}" \
    | sort -V | tail -1)
  pin=$(pin_version)
  [[ -n "${latest}" ]] || die "no tag matched ${regex}"
  [[ -n "${pin}" ]] || die "NGINX_VERSION not found in ${DOCKERFILE}"
  echo "pin=${pin} latest=${latest} hold=${hold:-none}"
  out pin "${pin}"
  out latest "${latest}"
  if ! ver_gt "${latest}" "${pin}"; then
    out update false; out reason "up-to-date"; return
  fi
  if [[ -n "${hold}" ]] && ! ver_gt "${latest}" "${hold}"; then
    out update false; out reason "hold ${hold}"; return
  fi
  out update true; out reason "new ${latest}"
}

cmd_busy() {
  local version=$1 branch found=""
  while read -r _ ref; do
    branch=${ref#refs/heads/}
    [[ "${branch}" == "main" || "${branch}" == auto/nginx-* ]] && continue
    git fetch -q --depth 1 origin "${branch}" || continue
    if git show "FETCH_HEAD:${DOCKERFILE}" 2>/dev/null | grep -q "NGINX_VERSION=${version}\b"; then
      found+="${branch} "
    fi
  done < <(git ls-remote --heads origin)
  echo "branches already on ${version}: ${found:-none}"
  out busy_branches "${found% }"
}

# tarball と署名を取って確かめる。成功したら SHA256 と署名者を変数に入れる
fetch_and_verify() {
  local version=$1 dir status fpr
  dir=$(mktemp -d)
  local tar="${dir}/nginx-${version}.tar.gz"
  local code
  code=$(curl -sS -o "${tar}" -w '%{http_code}' "${DOWNLOAD}/nginx-${version}.tar.gz")
  if [[ "${code}" == "404" ]]; then
    PUBLISHED=false; return 0
  fi
  [[ "${code}" == "200" ]] || die "download nginx-${version}.tar.gz: HTTP ${code}"
  curl -fsS -o "${tar}.asc" "${DOWNLOAD}/nginx-${version}.tar.gz.asc"
  export GNUPGHOME="${dir}/gnupg"
  mkdir -m 700 "${GNUPGHOME}"
  gpg --batch --quiet --import "${KEYS}" 2>/dev/null
  status=$(gpg --batch --status-fd 1 --verify "${tar}.asc" "${tar}" 2>/dev/null) \
    || die "PGP signature check failed for nginx-${version}.tar.gz"
  # VALIDSIG の最後の欄が主鍵の指紋
  fpr=$(awk '$2 == "VALIDSIG" {print $NF}' <<<"${status}" | head -1)
  [[ -n "${fpr}" && -n "${SIGNERS[${fpr}]+x}" ]] \
    || die "nginx-${version}.tar.gz is signed by an unlisted key (${fpr:-none}); check https://nginx.org/en/pgp_keys.html and add it to ${0}"
  PUBLISHED=true
  SHA256=$(sha256sum "${tar}" | cut -d' ' -f1)
  SIGNER=${SIGNERS[${fpr}]}
  echo "nginx-${version}: signature OK (${SIGNER} ${fpr}), sha256 ${SHA256}"
}

cmd_verify_pin() {
  local pin; pin=$(pin_version)
  fetch_and_verify "${pin}"
  [[ "${PUBLISHED}" == true ]] || die "nginx-${pin}.tar.gz not found"
  [[ "${SHA256}" == "$(pin_sha)" ]] || die "sha256 of nginx-${pin} (${SHA256}) differs from the pin in ${DOCKERFILE}"
  echo "pinned nginx-${pin}: signature and sha256 match"
}

cmd_prepare() {
  local version=$1 old_version old_app new_app
  old_version=$(pin_version)
  fetch_and_verify "${version}"
  out published "${PUBLISHED}"
  [[ "${PUBLISHED}" == true ]] || { echo "nginx-${version}.tar.gz is not on nginx.org yet"; return; }

  # Dockerfile: 版・ハッシュ・署名者のコメント
  sed -i -E \
    -e "s/(NGINX_VERSION=)\S+/\1${version}/" \
    -e "s/(NGINX_SHA256=)[0-9a-f]{64}/\1${SHA256}/" \
    -e "s|^# 署名（.*）を確かめたうえでハッシュを固定する$|# 署名（${SIGNER}）を確かめたうえでハッシュを固定する|" \
    "${DOCKERFILE}"
  [[ "$(pin_version)" == "${version}" && "$(pin_sha)" == "${SHA256}" ]] \
    || die "failed to update ${DOCKERFILE}"
  grep -qF "# 署名（${SIGNER}）" "${DOCKERFILE}" || die "signer comment not found in ${DOCKERFILE}"

  # config.json: 最後の数字を1つ上げる（数字とドットだけ。CLAUDE.md のリリース手順）
  old_app=$(jq -r .version "${CONFIG}")
  [[ "${old_app}" =~ ^[0-9]+(\.[0-9]+)*$ ]] || die "unexpected version format: ${old_app}"
  new_app="${old_app%.*}.$(( ${old_app##*.} + 1 ))"
  [[ "${old_app}" == *.* ]] || new_app=$(( old_app + 1 ))
  python3 -c 'import sys; from awesomeversion import AwesomeVersion as V; sys.exit(0 if V(sys.argv[2]) > V(sys.argv[1]) else 1)' \
    "${old_app}" "${new_app}" || die "AwesomeVersion: ${new_app} is not newer than ${old_app}"
  sed -i -E "0,/\"version\": \"${old_app//./\\.}\"/s//\"version\": \"${new_app}\"/" "${CONFIG}"
  [[ "$(jq -r .version "${CONFIG}")" == "${new_app}" ]] || die "failed to update ${CONFIG}"

  # CHANGELOG.md: 先頭に足して最新3件だけ残す
  python3 - "${CHANGELOG}" "${new_app}" "${old_version}" "${version}" <<'PY'
import re, sys
path, app, old, new = sys.argv[1:]
text = open(path, encoding="utf-8").read()
entries = [e.strip() for e in re.split(r"(?m)^(?=## )", text) if e.strip()]
series = ".".join(new.split(".")[:2])
entry = (f"## {app}\n\n"
         f"- nginx を {old} から {new} に更新した（新しい安定版を検知して自動で更新したもの）。\n"
         f"  変更点は https://nginx.org/en/CHANGES-{series} 、"
         f"直った脆弱性は https://nginx.org/en/security_advisories.html を参照")
entries = [entry] + entries
open(path, "w", encoding="utf-8").write("\n\n".join(entries[:3]) + "\n")
PY

  out old_version "${old_version}"
  out old_app "${old_app}"
  out new_app "${new_app}"
  out sha256 "${SHA256}"
  out signer "${SIGNER}"
  echo "prepared: nginx ${old_version} -> ${version}, ${APP} ${old_app} -> ${new_app}"
}

case "${1:-}" in
  check) cmd_check ;;
  busy) cmd_busy "${2:?version}" ;;
  prepare) cmd_prepare "${2:?version}" ;;
  verify-pin) cmd_verify_pin ;;
  *) die "usage: $0 check|busy <version>|prepare <version>|verify-pin" ;;
esac
