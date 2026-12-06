#!/usr/bin/env bash
# 準備のコンテナの中で、承認した集合 (標準入力の tar) から依存を取得して CHELLY_PREPARE_CACHE に書き出す。
# $1 は集合の hash。agent は CHELLY_PREPARE_CACHE を read-only で mount し、準備の /nix は見ない。
# 準備は取得だけで local の derivation を build しない。集合の中の repo 由来の builder を
# 網のあるこのコンテナで動かさないため。
set -euo pipefail
hash=$1
cache=$CHELLY_PREPARE_CACHE
stamp=$cache/prepared/$hash

# 同じ volume を使う準備が同時に走っても、store と cache に並行に書かない。
exec 9>"$cache/.lock"
flock 9
[[ -e $stamp ]] && exit 0

if ! command -v nix >/dev/null 2>&1; then
	/opt/nix-installer/install --no-daemon --no-channel-add --no-modify-profile
fi

src=$(mktemp -d)
tar --extract --file=- --directory="$src" --no-same-owner --no-same-permissions

if [[ -f $src/flake.nix ]]; then
	secret=/nix/var/chelly-prepare/secret
	mkdir -p "$cache/nix" "${secret%/*}"
	if [[ ! -s $secret ]]; then
		nix key generate-secret --key-name chelly-prepare-1 >"$secret.tmp"
		mv "$secret.tmp" "$secret"
	fi
	nix key convert-secret-to-public <"$secret" >"$cache/nix/public-key.tmp"
	mv "$cache/nix/public-key.tmp" "$cache/nix/public-key"

	# IFD も含めて、repo 由来の derivation をこのコンテナで build しない。
	nixf=(--accept-flake-config --max-jobs 0)
	system=$(nix config show system)
	# entrypoint と同じ順で、agent が入る開発環境を選ぶ。
	attr=$(nix eval "${nixf[@]}" --raw "path:$src#." --apply "
	  flake:
	  let s = \"$system\"; in
	  if flake ? devShells && flake.devShells ? \${s} && flake.devShells.\${s} ? default then \"devShells.\${s}.default\"
	  else if flake ? devShell && flake.devShell ? \${s} then \"devShell.\${s}\"
	  else if flake ? packages && flake.packages ? \${s} && flake.packages.\${s} ? default then \"packages.\${s}.default\"
	  else if flake ? defaultPackage && flake.defaultPackage ? \${s} then \"defaultPackage.\${s}\"
	  else \"\"")
	nix flake archive "${nixf[@]}" "path:$src"
	if [[ -n $attr ]]; then
		# --max-jobs 0 は substituter から取れない derivation で失敗するが、取れる build 入力は
		# --keep-going で取り切る。agent はそれを使って残りを自分で build する。
		nix build "${nixf[@]}" --no-link --keep-going "path:$src#$attr" || true
		# 網の一時的な失敗で取り残した path があれば stamp を置かず、次の起動で取り直す。
		if nix build "${nixf[@]}" --no-link --dry-run "path:$src#$attr" 2>&1 | grep -q 'will be fetched'; then
			echo "chelly-prepare: some dependencies could not be fetched" >&2
			exit 1
		fi
	fi
	nix copy --all --to "file://$cache/nix?secret-key=$secret&compression=zstd"
fi

mkdir -p "$cache/prepared"
touch "$stamp"
