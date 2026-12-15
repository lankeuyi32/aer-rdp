#!/usr/bin/env bash
set -euo pipefail

script=$(realpath "$(dirname "$0")/apply-builder-sync.sh")
work=$(mktemp -d)
archive="/tmp/aer-rdp-sync-$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n').tgz"
trap 'rm -f -- "$archive"; rm -rf -- "$work"' EXIT
export HOME="$work/home"
mkdir -p "$HOME" "$work/src/scripts"
cd "$work/src"
printf 'name: aer_rdp\n' > pubspec.yaml
printf 'members = ["crates/rdp-core"]\n' > Cargo.toml
printf 'true\r\n' > scripts/start.sh
printf 'old' > 'old tracked.txt'

sync_fixture() {
  tar -czf "$archive" .
  bash "$script" "$1" "$archive" "$(sha256sum "$archive" | cut -c1-64)" "${2:-sync}"
}

reject() {
  if sync_fixture "$@"; then
    echo "Unexpected success for $1" >&2
    exit 1
  fi
}

reject /
reject "$HOME"
reject "$work"
reject '~/../unsafe'
mkdir "$HOME/other"
touch "$HOME/other/private"
reject '~/other' adopt
[[ -f $HOME/other/private ]]
dest="$HOME/builder"
mkdir "$dest"
cp Cargo.toml pubspec.yaml "$dest/"
touch "$dest/unrelated"
reject '~/builder'
sync_fixture '~/builder' adopt
[[ $(cat "$dest/scripts/start.sh") == true ]]
printf 'remote edit' > "$dest/scripts/start.sh"
reject '~/builder'
[[ $(cat "$dest/scripts/start.sh") == 'remote edit' ]]
printf 'remote edit' > scripts/start.sh
rm 'old tracked.txt'
printf 'new' > new.txt
sync_fixture '~/builder'
[[ -f $dest/unrelated && ! -e "$dest/old tracked.txt" && -f $dest/new.txt ]]
printf 'local' > "$dest/new.txt"
rm new.txt
reject '~/builder'
[[ $(cat "$dest/new.txt") == local ]]
sync_fixture '~/fresh'
printf 'collision' > "$HOME/fresh/shared"
touch shared
reject '~/fresh'
[[ $(cat "$HOME/fresh/shared") == collision ]]
echo 'Builder sync checks passed.'
