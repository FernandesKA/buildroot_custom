#!/usr/bin/env bash
# Out-of-tree Buildroot builds for the FKA external tree: one build directory
# per board under $BR_BUILD_ROOT (default ~/build/br_custom), buildroot/ is
# never touched, and all builds share the download cache buildroot/dl.
#
#   build_all.sh navboard_2                     defconfig (if needed) + make
#   build_all.sh navboard_1 dnwt9002_som_lmk_v2 several boards, one after another
#   build_all.sh all -j16                       every defconfig from configs/
#   build_all.sh navboard_2 -k                  Linux + enabled kernel modules
#   build_all.sh dnwt9002_som_lmk_v2 -r adrv9002  package rebuild + full make
#   build_all.sh navboard_2 -c                  force re-applying the defconfig
#   build_all.sh pocket -m                       menuconfig, then build
#   build_all.sh --list | --help
#
# A board is named by any unique part of its defconfig name (or of its build
# dir name): 'rk7020f' = zynq_rk7020f_defconfig. Nothing about the boards is hard-coded: the
# boards, their build dirs, the kernel modules and the flashing hints are read
# from buildroot_external/, so a new defconfig needs no change here.
#
# Install once so 'build_all <board>' works from anywhere:
#   ln -sf "$PWD/build_all.sh" ~/.local/bin/build_all

set -o errexit -o nounset -o pipefail

# realpath first: the script is normally called through a ~/.local/bin/build_all symlink
REPO_ROOT=$(dirname -- "$(realpath -- "${BASH_SOURCE[0]}")")
BUILDROOT_DIR="$REPO_ROOT/buildroot"
EXTERNAL_DIR="$REPO_ROOT/buildroot_external"
CONFIGS_DIR="$EXTERNAL_DIR/configs"
EXTERNAL_VAR='$(BR2_EXTERNAL_FKA_PATH)'

# Root of the per-board out-of-tree (O=) build directories.
BUILD_ROOT=${BR_BUILD_ROOT:-$HOME/build/br_custom}
JOBS=${BR_JOBS:-$(nproc)}

BUILD_DIR_OVERRIDE=""
DRY_RUN=0
DO_DEFCONFIG=0
DO_MENUCONFIG=0
DO_SDK=0
DO_KERNEL=0
DO_DTS=0
LIST_MODE=0
REBUILD_PKGS=()
DIRCLEAN_PKGS=()
EXTRA_TARGETS=()
BOARD_NAMES=()

# filled by discover_boards: build-dir name -> defconfig name (no _defconfig suffix)
declare -A BOARDS=()

die() { printf "\nERROR: %s\n" "$*" >&2; exit 1; }

print_usage() {
	printf '\nUSAGE: %s [options] BOARD [BOARD...]\n' "$(basename "$0")"
	printf '\nBOARD is any unique part of a defconfig name (see --list), e.g.\n'
	printf '\trk7020f -> zynq_rk7020f_defconfig\n'
	printf '\nSeveral boards build one after another (in parallel they would race\n'
	printf "on the shared download cache %s/dl).\n" "$BUILDROOT_DIR"
	printf '\nOPTIONS:\n'
	printf '\t-a, --all                every defconfig from %s\n' "$CONFIGS_DIR"
	printf '\t-l, --list               boards, defconfigs, build dirs\n'
	printf '\t-o, --out DIR            build dir instead of %s/<board>\n' "$BUILD_ROOT"
	printf '\t-j, --jobs N             make -j (default: %s)\n' "$JOBS"
	printf '\t-c, --defconfig          (re-)apply the defconfig even if .config exists\n'
	printf '\t-m, --menuconfig         open menuconfig before building\n'
	printf '\t-s, --sdk                make sdk afterwards\n'
	printf '\t-k, --kernel             make linux-rebuild + rebuild the enabled kernel modules\n'
	printf '\t-D, --dts                make linux-rebuild + uboot-rebuild (board dts/ changed)\n'
	printf '\t-r, --rebuild PKG[,...]  make PKG-rebuild before the full build\n'
	printf '\t    --dirclean PKG[,...] make PKG-dirclean before the full build\n'
	printf '\t-M, --make TARGET[,...]  extra make targets before the full build\n'
	printf '\t-n, --dry-run            show the commands, run nothing\n'
	printf '\t-h, --help               this text\n'
	printf '\nENV: BR_BUILD_ROOT (default %s), BR_JOBS\n' "$BUILD_ROOT"
	printf 'An already configured build dir is reused, so the short and the full\n'
	printf 'board name can point at the same directory.\n'
}

# Build-dir name for a defconfig: the defconfig name without the suffix, with a
# leading platform family (zynq_/zynqmp_) dropped. Existing directories are
# matched under either name (see existing_build_dir), so names already in use
# keep working.
board_key_for() {
	local def=$1 key=$1
	case $def in
		zynqmp_*) key=${def#zynqmp_} ;;
		zynq_*) key=${def#zynq_} ;;
	esac
	[[ -n $key ]] && printf '%s' "$key" || printf '%s' "$def"
}

discover_boards() {
	local file def key other
	for file in "$CONFIGS_DIR"/*_defconfig; do
		[[ -f $file ]] || continue
		def=${file##*/}
		def=${def%_defconfig}
		key=$(board_key_for "$def")
		if [[ -n ${BOARDS[$key]:-} && ${BOARDS[$key]} != "$def" ]]; then
			# two defconfigs would share a build dir: keep both under their full name
			other=${BOARDS[$key]}
			unset 'BOARDS[$key]'
			BOARDS[$other]=$other
			BOARDS[$def]=$def
		fi
		BOARDS[$key]=$def
	done
	[[ ${#BOARDS[@]} -gt 0 ]] || die "no defconfigs found in '$CONFIGS_DIR'"
}

# key for a user-supplied board name; empty + return 1 when ambiguous/unknown
lookup_board() {
	local name=$1 n key def found=() matches=()
	n=${name%_defconfig}
	for key in "${!BOARDS[@]}"; do
		def=${BOARDS[$key]}
		if [[ ${key,,} == "${n,,}" || ${def,,} == "${n,,}" ]]; then
			printf '%s' "$key"
			return 0
		fi
		if [[ ${def,,} == *"${n,,}"* || ${key,,} == *"${n,,}"* ]]; then
			matches+=("$key")
		fi
		found+=("$def")
	done
	if [[ ${#matches[@]} -eq 1 ]]; then
		printf '%s' "${matches[0]}"
		return 0
	fi
	if [[ ${#matches[@]} -gt 1 ]]; then
		printf 'board name "%s" is ambiguous: it matches %s. Be more specific.\n' \
			"$name" "$(printf '%s' "${matches[*]}" | tr ' ' ', ')" >&2
	else
		printf 'unknown board "%s". Known defconfigs: %s\n' \
			"$name" "$(printf '%s\n' "${BOARDS[@]}" | sort | tr '\n' ' ')" >&2
	fi
	return 1
}

# Prefer an already configured build dir (under the short or the full name) so
# the script lands in the trees that exist instead of making a second one.
existing_build_dir() {
	local key=$1 def=$2 d
	for d in "$BUILD_ROOT/$key" "$BUILD_ROOT/$def"; do
		if [[ -e $d/.config ]]; then
			printf '%s' "$d"
			return 0
		fi
	done
	return 1
}

print_list() {
	local key def existing
	printf "%-22s %-30s %s\n" "BOARD" "DEFCONFIG" "BUILD DIR"
	for key in $(printf '%s\n' "${!BOARDS[@]}" | sort); do
		def=${BOARDS[$key]}
		existing=$(existing_build_dir "$key" "$def") || true
		printf "%-22s %-30s %s\n" "$key" "${def}_defconfig" "${existing:-$BUILD_ROOT/$key}"
	done
}

while [[ $# -gt 0 ]]; do
	case "$1" in
		-a | --all) BOARD_NAMES+=(all) ;;
		-l | --list) LIST_MODE=1 ;;
		-o | --out) [[ -n ${2:-} ]] || die "$1 needs a directory"; BUILD_DIR_OVERRIDE=$2; shift ;;
		-j | --jobs) [[ -n ${2:-} ]] || die "$1 needs a number"; JOBS=$2; shift ;;
		-c | --defconfig) DO_DEFCONFIG=1 ;;
		-m | --menuconfig) DO_MENUCONFIG=1 ;;
		-s | --sdk) DO_SDK=1 ;;
		-k | --kernel) DO_KERNEL=1 ;;
		-D | --dts) DO_DTS=1 ;;
		-r | --rebuild) [[ -n ${2:-} ]] || die "$1 needs a package list"; REBUILD_PKGS+=("$2"); shift ;;
		--dirclean) [[ -n ${2:-} ]] || die "$1 needs a package list"; DIRCLEAN_PKGS+=("$2"); shift ;;
		-M | --make) [[ -n ${2:-} ]] || die "$1 needs a target list"; EXTRA_TARGETS+=("$2"); shift ;;
		-n | --dry-run) DRY_RUN=1 ;;
		-h | --help) print_usage; exit 0 ;;
		--) shift; break ;;
		-*) print_usage >&2; die "invalid option '$1'" ;;
		*) BOARD_NAMES+=("$1") ;;
	esac
	shift
done

[[ -f "$BUILDROOT_DIR/Makefile" ]] || die "no Buildroot in '$BUILDROOT_DIR' - run 'git submodule update --init --recursive'"
[[ -d "$CONFIGS_DIR" ]] || die "no external tree in '$EXTERNAL_DIR'"

discover_boards

if [[ $LIST_MODE -eq 1 ]]; then
	print_list
	exit 0
fi

[[ ${#BOARD_NAMES[@]} -gt 0 ]] || { print_usage >&2; die "no board given (or use --all)"; }

TARGETS=()
for name in "${BOARD_NAMES[@]}"; do
	if [[ $name == all ]]; then
		for key in $(printf '%s\n' "${!BOARDS[@]}" | sort); do
			TARGETS+=("$key")
		done
		continue
	fi
	key=$(lookup_board "$name") || die "see --list"
	TARGETS+=("$key")
done

if [[ -n $BUILD_DIR_OVERRIDE && ${#TARGETS[@]} -ne 1 ]]; then
	die "--out only works with a single board"
fi

# "a,b c" -> a c b as separate words
split_list() {
	local item sub items=()
	for item in "$@"; do
		IFS=', ' read -r -a sub <<< "$item"
		for sub in "${sub[@]}"; do
			[[ -n $sub ]] && items+=("$sub")
		done
	done
	[[ ${#items[@]} -gt 0 ]] && printf '%s\n' "${items[@]}"
	return 0
}

run() {
	if [[ $DRY_RUN -eq 1 ]]; then
		printf '  + %s\n' "$*"
		return 0
	fi
	"$@"
}

br_make() {
	local out=$1
	shift
	run make -C "$BUILDROOT_DIR" O="$out" BR2_EXTERNAL="$EXTERNAL_DIR" "$@"
}

# External packages that build kernel modules, read from their .mk files.
all_kmod_packages() {
	local mk
	for mk in "$EXTERNAL_DIR"/package/*/*.mk; do
		[[ -f $mk ]] || continue
		grep -qF '$(eval $(kernel-module))' "$mk" || continue
		basename -- "$(dirname -- "$mk")"
	done
}

# fills global ENABLED_KMODS with the kernel modules $1/.config enables
enabled_kmods() {
	local out=$1 pkg symbol
	ENABLED_KMODS=()
	for pkg in $(all_kmod_packages | sort); do
		symbol=$(grep -m1 -oE '^config BR2_PACKAGE_[A-Z0-9_]+' "$EXTERNAL_DIR/package/$pkg/Config.in" 2>/dev/null)
		symbol=${symbol#config }
		symbol=${symbol:-BR2_PACKAGE_${pkg^^}}
		if grep -qxF "${symbol}=y" "$out/.config" 2>/dev/null; then
			ENABLED_KMODS+=("$pkg")
		fi
	done
}

# Fills global BROKEN_PATHS with the $(BR2_EXTERNAL_FKA_PATH)/... paths of
# $1/.config that do not exist in this tree. A reused .config written before a
# board-directory rename (navboard_ew -> navboard_2) otherwise dies inside make
# with "BR2_GLOBAL_PATCH_DIR contains nonexistent directory".
broken_config_paths() {
	local token
	BROKEN_PATHS=()
	while read -r token; do
		# Buildroot expands glob patterns itself (e.g. the dnwt9002 boards'
		# BR2_TARGET_UBOOT_CUSTOM_DTS_PATH="$(BR2_EXTERNAL_FKA_PATH)/.../dts/*"),
		# so only plain paths are checked here.
		case $token in
			*'*'*|*'?'*|*'['*) continue ;;
		esac
		[[ -e "$EXTERNAL_DIR/${token#*)/}" ]] || BROKEN_PATHS+=("$token")
	done < <(awk -v n="$EXTERNAL_VAR" '
		{
			line = $0
			while ((i = index(line, n)) > 0) {
				path = substr(line, i)
				q = index(path, "\""); s = index(path, " ")
				if (q > 0 && (s == 0 || q < s)) path = substr(path, 1, q - 1)
				else if (s > 0) path = substr(path, 1, s - 1)
				print path
				line = substr(line, i + length(n))
			}
		}' "$1" | sort -u)
}

# The board directory (buildroot_external/board/<...>) a defconfig uses: the
# parent directory that holds the most distinct $(BR2_EXTERNAL_FKA_PATH)/board/...
# references of that defconfig, the deepest one on ties. Works also for boards
# whose post-build/post-image scripts belong to Buildroot itself (zcu106,
# rk7020f, RPi).
board_dir_for() {
	local defconfig_file=$1 refs rel
	refs=$(awk -v n="$EXTERNAL_VAR/board/" '
		{
			line = $0
			while ((i = index(line, n)) > 0) {
				path = substr(line, i + length(n))
				q = index(path, "\""); s = index(path, " ")
				if (q > 0 && (s == 0 || q < s)) path = substr(path, 1, q - 1)
				else if (s > 0) path = substr(path, 1, s - 1)
				sub(/[/*]+$/, "", path)
				dir = path
				if (sub(/\/[^\/]*$/, "", dir) == 0) dir = "."
				print dir "\t" path
				line = substr(line, i + length(n))
			}
		}' "$defconfig_file")
	[[ -n $refs ]] || return 1
	rel=$(printf '%s\n' "$refs" |
		awk -F '\t' '
			{ if (!seen[$1, $2]++) count[$1]++ }
			END { for (d in count) printf "%d %d %s\n", count[d], split(d, unused, "/"), d }' |
		sort -k1,1nr -k2,2nr -k3,3 | awk 'NR == 1 { print $3 }')
	if [[ -z $rel || $rel == "." ]]; then
		printf '%s' "$EXTERNAL_DIR/board"
		return 0
	fi
	printf '%s' "$EXTERNAL_DIR/board/$rel"
}

# Hints are derived from what this board actually has: its board directory, its
# .config and its images/ - so new boards are covered without editing this file.
flash_hints() {
	local out=$1 board_dir=$2
	local docs=() doc
	if [[ -n $board_dir && -x "$board_dir/scripts/jfull.sh" ]]; then
		printf '  JTAG flash: %s %s\n' "$board_dir/scripts/jfull.sh" "$out"
	fi
	if [[ -n $board_dir && -x "$board_dir/scripts/flash_sdcard.sh" ]]; then
		printf '  SD-card: %s %s/images/sdcard.img /dev/sdX\n' "$board_dir/scripts/flash_sdcard.sh" "$out"
	fi
	if [[ -e "$out/images/sdcard.img" ]]; then
		printf '  SD-card: sudo dd if=%s/images/sdcard.img of=/dev/sdX bs=4M status=progress conv=fsync\n' "$out"
	fi
	if [[ -e "$out/images/update.swu" ]]; then
		printf '  OTA (rootfs+kernel): ssh root@<board> "fwupdate -" < %s/images/update.swu\n' "$out"
		if grep -qxF 'BR2_TARGET_UBOOT_SPL=y' "$out/.config" 2>/dev/null; then
			printf '  (OTA does not update SPL/U-Boot in the boot partition)\n'
		fi
	fi
	for script in "$out"/images/start-*.sh; do
		[[ -x $script ]] && printf '  Run: %s\n' "$script"
	done
	if [[ -n $board_dir ]]; then
		for doc in "$board_dir"/README.md "$board_dir"/readme.txt "$board_dir"/FLASHING.md; do
			[[ -e $doc ]] && docs+=("$doc")
		done
	fi
	if [[ ${#docs[@]} -gt 0 ]]; then
		printf '  Details: %s\n' "${docs[*]}"
	elif [[ -n $board_dir ]]; then
		printf '  Board dir: %s\n' "$board_dir"
	fi
	printf '  Later: cd %s && make menuconfig && make  (O and BR2_EXTERNAL are already in its Makefile wrapper)\n' "$out"
}

build_board() {
	local key=$1 def out stamp old_stamp target dur
	def=${BOARDS[$key]}
	local defconfig_file="$CONFIGS_DIR/${def}_defconfig"
	[[ -f $defconfig_file ]] || die "defconfig '$defconfig_file' not found"

	if [[ -n $BUILD_DIR_OVERRIDE ]]; then
		out=$(realpath -m -- "$BUILD_DIR_OVERRIDE")
		case $out in
			"$BUILDROOT_DIR"/*) die "build dir '$out' must not live inside '$BUILDROOT_DIR'" ;;
		esac
	else
		out=$(existing_build_dir "$key" "$def") || true
		out=${out:-$BUILD_ROOT/$key}
	fi

	run mkdir -p -- "$out"

	local board_dir
	board_dir=$(board_dir_for "$defconfig_file") || true

	printf '\n=== %s\n' "$key"
	printf "  build dir: %s\n" "$out"
	printf "  defconfig: %s_defconfig\n" "$def"
	[[ -n $board_dir ]] && printf "  board dir: %s\n" "$board_dir"

	# .config is only reset on a fresh directory or with -c: a build dir the
	# user configured by hand keeps its local menuconfig tweaks.
	local stamp_file="$out/.defconfig.stamp" stamp old_stamp
	stamp=$(sha256sum "$defconfig_file" | cut -d' ' -f1)
	old_stamp=$(cat "$stamp_file" 2>/dev/null) || old_stamp=""
	if [[ ! -e "$out/.config" ]]; then
		br_make "$out" "${def}_defconfig" || return 1
		[[ $DRY_RUN -eq 1 ]] || printf '%s\n' "$stamp" >"$stamp_file"
	elif [[ $DO_DEFCONFIG -eq 1 ]]; then
		printf "  -c: re-applying the defconfig (local menuconfig changes are lost)\n"
		br_make "$out" "${def}_defconfig" || return 1
		[[ $DRY_RUN -eq 1 ]] || printf '%s\n' "$stamp" >"$stamp_file"
	else
		if [[ -z $old_stamp ]]; then
			printf "  existing build dir: recording its defconfig, keeping .config (use -c to re-apply)\n"
			[[ $DRY_RUN -eq 1 ]] || printf '%s\n' "$stamp" >"$stamp_file"
		elif [[ $stamp != "$old_stamp" ]]; then
			printf "  WARNING: %s_defconfig changed since this build dir was configured\n" "$def"
			printf "           keeping %s/.config as is; re-apply it with -c\n" "$out"
		else
			printf "  defconfig unchanged, keeping %s/.config\n" "$out"
		fi
		broken_config_paths "$out/.config"
		if [[ ${#BROKEN_PATHS[@]} -gt 0 ]]; then
			printf "  ERROR: %s/.config references %d path(s) of the external tree that no longer exist:\n" \
				"$out" "${#BROKEN_PATHS[@]}"
			for token in "${BROKEN_PATHS[@]:0:6}"; do
				printf "         %s\n" "$token"
			done
			[[ ${#BROKEN_PATHS[@]} -gt 6 ]] && printf "         ... (%d more)\n" $((${#BROKEN_PATHS[@]} - 6))
			printf "  The board directory was probably renamed after this dir was configured.\n"
			printf "  Re-apply the defconfig: %s -c %s (menuconfig-local tweaks are lost)\n" "$0" "$key"
			return 1
		fi
	fi

	if [[ $DO_MENUCONFIG -eq 1 ]]; then
		br_make "$out" menuconfig || return 1
	fi

	for target in $(split_list "${DIRCLEAN_PKGS[*]:-}"); do
		br_make "$out" "${target}-dirclean" || return 1
	done
	for target in $(split_list "${REBUILD_PKGS[*]:-}"); do
		br_make "$out" "${target}-rebuild" || return 1
	done
	for target in $(split_list "${EXTRA_TARGETS[*]:-}"); do
		br_make "$out" "$target" || return 1
	done

	if [[ $DO_DTS -eq 1 ]]; then
		printf "  board dts/ changed -> rebuilding Linux and U-Boot\n"
		br_make "$out" linux-rebuild uboot-rebuild || return 1
	fi

	if [[ $DO_KERNEL -eq 1 ]]; then
		enabled_kmods "$out"
		if [[ ${#ENABLED_KMODS[@]} -gt 0 ]]; then
			printf "  kernel changed -> rebuilding Linux + %s\n" "${ENABLED_KMODS[*]}"
			br_make "$out" linux-rebuild "${ENABLED_KMODS[@]/%/-rebuild}" || return 1
		elif [[ -e "$out/.config" ]]; then
			printf "  kernel changed -> rebuilding Linux (no kernel modules in %s/.config)\n" "$out"
			br_make "$out" linux-rebuild || return 1
		else
			# only reachable while .config does not exist yet, i.e. in a dry run
			local kmod_pkg kmod_targets=()
			for kmod_pkg in $(all_kmod_packages); do
				kmod_targets+=("${kmod_pkg}-rebuild")
			done
			printf "  kernel changed -> rebuilding Linux + every kernel module of the tree: %s\n" "${kmod_targets[*]}"
			br_make "$out" linux-rebuild "${kmod_targets[@]}" || return 1
		fi
	fi

	br_make "$out" -j"$JOBS" || return 1

	if [[ $DO_SDK -eq 1 ]]; then
		br_make "$out" sdk || return 1
	fi

	dur=$((SECONDS - board_start))
	printf "  done in %dm%02ds, artifacts in %s/images/\n" $((dur / 60)) $((dur % 60)) "$out"
	if [[ $DRY_RUN -eq 0 ]]; then
		ls -lht -- "$out/images" 2>/dev/null | sed -e '1d' -e 's/^/  /' | head -n 25
	fi
	printf 'Hints:\n'
	flash_hints "$out" "$board_dir"
	return 0
}

FAILED=()
for board in "${TARGETS[@]}"; do
	board_start=$SECONDS
	if ! build_board "$board"; then
		FAILED+=("$board")
		printf "\nERROR: build of '%s' failed\n" "$board" >&2
	fi
done

if [[ ${#FAILED[@]} -gt 0 ]]; then
	printf '\nFailed: %s\n' "${FAILED[*]}" >&2
	exit 1
fi
printf '\nDone: %s\n' "${TARGETS[*]}"
