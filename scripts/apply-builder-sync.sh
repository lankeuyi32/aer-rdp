#!/usr/bin/env bash
set -euo pipefail

fail() {
  printf '%s\n' "$1" >&2
  exit 1
}

target=$1
archive=$2
digest=$3
mode=$4
[[ $archive =~ ^/tmp/aer-rdp-sync-[a-f0-9]{32}\.tgz$ ]] || fail "Unexpected archive path"
trap 'rm -f -- "$archive"' EXIT
[[ ! -L $archive && -f $archive && -O $archive ]] || fail "Invalid sync archive"
printf '%s *%s\n' "$digest" "$archive" | sha256sum -c - >/dev/null || fail "Sync archive checksum mismatch"

case "$target" in
  "~/"*) target="$HOME/${target:2}" ;;
  /*) ;;
  *) fail "Expected an absolute path or ~/subdirectory" ;;
esac
[[ ! $target =~ (^|/)\.\.?(/|$) ]] || fail "Unsafe directory components"
root=$(realpath -m -- "$target")
home=$(realpath -- "$HOME")
[[ $root == "$(realpath -ms -- "$target")" && $root != / && $home/ != "$root/"* ]] ||
  fail "Refusing root, home, an ancestor of home or a symlink"
mkdir -p -- "$root"
cd -- "$root"
manifest=.aer-rdp-sync.sha256
[[ ! -L $manifest ]] || fail "Invalid sync manifest"
if [[ -e $manifest ]]; then
  [[ -f $manifest ]] && grep -Eq '^[0-9a-f]{64} \*pubspec\.yaml$' "$manifest" ||
    fail "Invalid sync manifest"
elif [[ -n $(find . -mindepth 1 -maxdepth 1 -print -quit) ]]; then
  [[ $mode == adopt && ! -L pubspec.yaml && ! -L Cargo.toml && -f pubspec.yaml && -f Cargo.toml ]] &&
    grep -Eq '^name: aer_rdp[[:space:]]*$' pubspec.yaml &&
    grep -Fq '"crates/rdp-core"' Cargo.toml ||
    fail "Unmanaged directory. Use an empty directory or -AdoptExisting for an existing aer-rdp builder."
fi

stage=$(mktemp -d .aer-rdp-sync.XXXXXXXX)
trap 'rm -f -- "$archive"; rm -rf -- "$stage"' EXIT
mkdir "$stage/files"
tar -xzf "$archive" -C "$stage/files" --no-same-owner
[[ -f $stage/files/pubspec.yaml && -f $stage/files/Cargo.toml ]] || fail "Incomplete archive"
[[ -z $(find "$stage/files" ! -type d ! -type f -print -quit) ]] || fail "Unsupported archive entry"

check_path() {
  local path=$1
  [[ -n $path && $path != /* && $path != .aer-rdp-sync* && ! $path =~ (^|/)(\.git|\.\.?)(/|$) &&
     ! -L $path && ( ! -e $path || -f $path ) && $(realpath -m -- "$path") == "$root/$path" ]] ||
    fail "Unsafe sync path: $path"
}

(
  cd "$stage/files"
  find . -type f -printf '%P\0' | while IFS= read -r -d '' path; do
    case "$path" in
      scripts/*.sh|ios/Scripts/*.sh) sed -i 's/\r$//' "$path"; chmod +x "$path" ;;
    esac
    sha256sum -b -- "$path"
  done
) > "$stage/next"
declare -A managed=()
stale=()
if [[ -f $manifest ]]; then
  while IFS= read -r entry; do
    [[ $entry =~ ^([0-9a-f]{64})' *'(.+)$ ]] || fail "Invalid sync manifest entry"
    hash=${BASH_REMATCH[1]}
    path=${BASH_REMATCH[2]}
    check_path "$path"
    managed["$path"]=$hash
    if [[ -f $path && ! -e $stage/files/$path ]]; then
      printf '%s *%s\n' "$hash" "$path" | sha256sum -c - >/dev/null ||
        fail "Modified stale file preserved: $path"
      stale+=("$path")
    fi
  done < "$manifest"
fi
while IFS= read -r entry; do
  path=${entry:66}
  check_path "$path"
  if [[ -f $manifest && -e $path ]]; then
    actual=$(sha256sum -b -- "$path")
    [[ ${actual:0:64} == "${managed[$path]-}" || $actual == "$entry" ]] ||
      fail "Unmanaged or modified file would be overwritten: $path"
  fi
done < "$stage/next"
while IFS= read -r entry; do
  path=${entry:66}
  mkdir -p -- "$(dirname -- "$path")"
  mv -f -- "$stage/files/$path" "$path"
done < "$stage/next"
for path in "${stale[@]}"; do rm -f -- "$path"; done
mv -f -- "$stage/next" "$manifest"
