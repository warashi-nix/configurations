#!/usr/bin/env bash
# chelly の起動の前に、--profile NAME で選んだ agent の profile の設定を mount に足して次の入口に渡す。
# profile を選ばない起動は image の設定のままにする。
# 設定は Nix の wrapper が CHELLY_PROFILE_* で渡す。次の入口には渡さない。
#   CHELLY_PROFILE_MOUNTS        chelly の設定にある additional_mounts (カンマ区切り)
#   CHELLY_PROFILE_WEB_SETTINGS  web profile で image の managed settings に重ねるファイル
#   CHELLY_PROFILE_NEXT          profile を選んだ後に呼ぶ入口
set -euo pipefail

usage() {
	echo "usage: chelly [--profile NAME] [--handoff NAME] run [-- command [args...]]" >&2
	exit 2
}

fail() {
	echo "chelly: $*" >&2
	exit 1
}

base_mounts=$CHELLY_PROFILE_MOUNTS
web_settings=$CHELLY_PROFILE_WEB_SETTINGS
next=$CHELLY_PROFILE_NEXT
unset CHELLY_PROFILE_MOUNTS CHELLY_PROFILE_WEB_SETTINGS CHELLY_PROFILE_NEXT

profiles=(web)

# cobra の補完 (__complete ARGS... 入力中の語) のうち、本体が知らない --profile の部分を受ける。
if [[ ${1:-} == __complete || ${1:-} == __completeNoDesc ]] && [[ ${2:-} == --profile ]]; then
	if [[ $# -eq 3 ]]; then
		for profile in "${profiles[@]}"; do
			[[ $profile == "$3"* ]] && echo "$profile"
		done
		# 4 は ShellCompDirectiveNoFileComp。
		echo :4
		exit 0
	fi
	exec "$next" "$1" "${@:4}"
fi

[[ ${1:-} == --profile ]] || exec "$next" "$@"
[[ $# -ge 3 ]] || usage
# 設定を重ねる mount は run にしか効かないので、他の subcommand では profile を受けない。
[[ $3 == run || $3 == --handoff ]] || usage
case $2 in
web)
	# agent が書き換えられないよう read-only で重ねる。
	mount="$web_settings:/etc/claude-code/managed-settings.json:ro"
	;;
*) fail "unknown profile '$2'" ;;
esac
shift 2
export CHELLY_ADDITIONAL_MOUNTS="${CHELLY_ADDITIONAL_MOUNTS:-$base_mounts},$mount"
exec "$next" "$@"
