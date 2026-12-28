#!/usr/bin/env bash
# The run proves who it is with its own GitHub OIDC token; the pipemesh_run
# handle only names the job run it was dispatched for. Pipemesh answers with
# what that job's consumes: grants — nothing else (DESIGN-V59 §7).
# It calls the instance's runtime surface, /api/runtime/actions (DESIGN-V121
# §8), which instances have answered since 2026-10-28. With registry-login,
# it also asks for a login to Pipemesh's registry (DESIGN-V142 §3) for the
# job's whole reach: pull on the images it consumes, push on its oci keys'
# places.
set -euo pipefail

if [ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ]; then
  echo "::error::pipemesh/consume needs an OIDC token: add 'permissions: { id-token: write }' to the job"
  exit 1
fi
if [ -z "${PM_RUN:-}" ]; then
  echo "::error::no pipemesh_run — this workflow must be dispatched by Pipemesh and declare the pipemesh_run input"
  exit 1
fi

urlencode() { python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"; }
PM_URL=${PM_URL%/}
token=$(curl -fsS -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
  "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=$(urlencode "$PM_URL")" \
  | python3 -c 'import json, sys; print(json.load(sys.stdin)["value"])')
echo "::add-mask::$token"

query="run=$(urlencode "$PM_RUN")"
if [ -n "${PM_ONLY:-}" ]; then query="$query&artifacts=$(urlencode "$PM_ONLY")"; fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
code=$(curl -sS -o "$work/entries.tsv" -w '%{http_code}' -X POST \
  -H "Authorization: Bearer $token" "$PM_URL/api/runtime/actions/inputs?$query" || echo 000)
if [ "$code" != 200 ]; then
  echo "::error::Pipemesh refused (HTTP $code): $(cat "$work/entries.tsv" 2>/dev/null)"
  exit 1
fi

sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum | cut -d' ' -f1; else shasum -a 256 | cut -d' ' -f1; fi; }

# An entry's digest as Pipemesh computes it: `file` and the content, or
# `dir` and the sorted list of its files (path, sha256) and symbolic links
# (path, target).
entry_digest() {
  if [ -d "$1" ]; then
    { printf 'dir\n'; (cd "$1" && { file_rows; link_rows; } | LC_ALL=C sort); } | sha256
  else
    { printf 'file\n'; cat "$1"; } | sha256
  fi
}
file_rows() {
  find . -type f -print | while IFS= read -r f; do
    printf '%s\t%s\n' "${f#./}" "$(sha256 < "$f")"
  done
}
link_rows() {
  find . -type l -print | while IFS= read -r f; do
    printf '%s\t-> %s\n' "${f#./}" "$(readlink "$f")"
  done
}

# land <variable> <archive> <folder> <root> <digest>: the zstd'd tar unpacked
# beside its folder (.pipemesh-artifacts/<job>/<key>, DESIGN-V155 §3.3) and
# checked against the digest Pipemesh stored it with, then its one member
# moved in: as the folder when a directory, into it when a file. The
# folder is replaced whole, as in a hosted job.
land() {
  local lvar=$1 larchive=$2 lfolder=$3 lroot=$4 ldigest=$5 ltmp lgot
  ltmp="$(dirname "$lfolder")/.unpacking-$(basename "$lfolder")"
  rm -rf "$ltmp" && mkdir -p "$ltmp"
  if ! zstd -d -c -q "$larchive" | tar -xf - -C "$ltmp"; then
    echo "::error::$lvar: unpacking FAILED"; rm -rf "$ltmp"; return 1
  fi
  if [ ! -e "$ltmp/$lroot" ] && [ ! -L "$ltmp/$lroot" ]; then
    echo "::error::$lvar: the archive holds no $lroot"; rm -rf "$ltmp"; return 1
  fi
  lgot="sha256:$(cd "$ltmp" && entry_digest "$lroot")"
  if [ "$lgot" != "$ldigest" ]; then
    echo "::error::$lvar: the archive holds $lgot, not the $ldigest it was stored as: refused"; rm -rf "$ltmp"; return 1
  fi
  rm -rf "$lfolder"
  if [ -d "$ltmp/$lroot" ] && [ ! -L "$ltmp/$lroot" ]; then
    mv "$ltmp/$lroot" "$lfolder"
  else
    mkdir -p "$lfolder" && mv "$ltmp/$lroot" "$lfolder/"
  fi
  rm -rf "$ltmp"
}

mkdir -p "$PM_PATH"
# A line per entry: variable, type, value, digest, then a file entry's
# download URL, its folder and the path its archive holds (`-` otherwise).
while IFS=$'\t' read -r var type value digest url folder root; do
  [ -n "$var" ] || continue
  root=${root%$'\r'}
  if [ "$type" = file ]; then
    case "$folder" in
      .pipemesh-artifacts/*/*) ;;
      *) echo "::error::$PM_URL names no folder for $var: it predates .pipemesh-artifacts/ (DESIGN-V155), which this action needs"; exit 1 ;;
    esac
    if ! command -v zstd >/dev/null 2>&1; then
      echo "::error::Pipemesh's archives are zstd'd tars and this runner has no zstd: install it (apt-get install zstd, brew install zstd) before this step"
      exit 1
    fi
    if [[ "$url" == "$PM_URL"* ]]; then
      curl -fsS -H "Authorization: Bearer $token" "$url" -o "$work/entry.tar.zst"
    else
      curl -fsS "$url" -o "$work/entry.tar.zst"
    fi
    if [ "$PM_PATH" != "." ]; then folder="${PM_PATH%/}/$folder"; value="${PM_PATH%/}/$value"; fi
    land "$var" "$work/entry.tar.zst" "$folder" "$root" "$digest"
  fi
  echo "$var=$value" >> "$GITHUB_ENV"
  echo "[pipemesh] $var=$value ($digest)"
done < "$work/entries.tsv"

{
  echo 'manifest<<PIPEMESH_MANIFEST_EOF'
  cut -f1-4 "$work/entries.tsv"
  echo 'PIPEMESH_MANIFEST_EOF'
} >> "$GITHUB_OUTPUT"

if [ "${PM_REGISTRY_LOGIN:-false}" != true ]; then exit 0; fi
# 409: Pipemesh hasn't matched this run to its job yet, which a push needs
# (only the run Pipemesh dispatched pushes); it takes a few seconds.
for attempt in $(seq 1 24); do
  code=$(curl -sS -D "$work/login.headers" -o "$work/login.tsv" -w '%{http_code}' -X POST \
    -H "Authorization: Bearer $token" "$PM_URL/api/runtime/actions/images/credential?run=$(urlencode "$PM_RUN")" || echo 000)
  [ "$code" = 409 ] && [ "$attempt" -lt 24 ] || break
  sleep 5
done
if [ "$code" != 200 ]; then
  echo "::error::Pipemesh refused a registry login (HTTP $code): $(cat "$work/login.tsv" 2>/dev/null)"
  exit 1
fi
registry=$(grep -i '^pipemesh-registry:' "$work/login.headers" | tail -n 1 | cut -d: -f2- | tr -d ' \r' || true)
IFS=$'\t' read -r user pass < "$work/login.tsv" || [ -n "$user" ]
pass=${pass%$'\r'}
if [ -z "$registry" ] || [ -z "$user" ] || [ -z "$pass" ]; then
  echo "::error::$PM_URL answered no registry login: it may predate registry logins for GitHub Actions runs"
  exit 1
fi
echo "::add-mask::$pass"
refused=$(grep -i '^pipemesh-push-refused:' "$work/login.headers" | tail -n 1 | cut -d: -f2- | sed 's/^ *//' | tr -d '\r' || true)
if [ -n "$refused" ]; then
  echo "::warning::this login only pulls: $refused"
fi
{
  echo "registry=$registry"
  echo "registry-username=$user"
  echo "registry-password=$pass"
} >> "$GITHUB_OUTPUT"
if command -v docker >/dev/null 2>&1; then
  printf '%s' "$pass" | docker login "$registry" -u "$user" --password-stdin >/dev/null
  echo "[pipemesh] docker logged in to $registry (valid 15 minutes)"
else
  echo "[pipemesh] no docker here: log in to $registry with this step's outputs registry-username and registry-password, e.g."
  echo "[pipemesh]   crane auth login $registry -u \"\$USER\" -p \"\$PASS\""
fi
