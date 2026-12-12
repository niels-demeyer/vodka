#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
#
# run-linux.sh - run VODKA (vodka.exe) on Linux under Proton, through umu-launcher.
#
# VODKA is a Windows program and officially supports Windows only. This is an
# unofficial wrapper: it runs the Windows build in its own Proton prefix, with
# its own saves and caches, and sets what the code expects under Wine/Proton.
# Its approach follows LarpCity's linux/run.sh (github.com/larpcity/larp,
# GPL-3.0-or-later), rewritten for VODKA; see build_env for the settings.
#
# Needs: bash 4+, umu-run (umu-launcher), a Proton build (GE-Proton 11-16 or
# newer, or Proton Experimental), and an NVIDIA RTX card on the proprietary
# driver (VODKA's own requirement). First run:
#
#   scripts/run-linux.sh --setup-only --dlss-dir /folder/with/nvngx_dlss.dll
#   scripts/run-linux.sh /path/to/game_scarlett_master.exe
#
# `--help` lists the options and the settings that can go in
# ~/.config/vodka/linux.env.

set -euo pipefail

SCRIPT_PATH="$(readlink -f -- "${BASH_SOURCE[0]}")"
SCRIPT_DIR="${SCRIPT_PATH%/*}"
ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd -P)"

# What the EXIT trap of a launch cleans up.
BATCH=""
TAIL_PID=""

# --------------------------------------------------------------------------
# Small helpers
# --------------------------------------------------------------------------

say() { printf '%s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
usage_error() { printf 'error: %s\nTry --help.\n' "$*" >&2; exit 2; }
row() { printf '  %-17s %s\n' "$1" "$2"; }

abspath() { realpath -m -- "$1"; }

# A Linux path as the Windows program sees it: Wine's Z: drive is the root.
to_wine() {
  local p
  p="$(abspath "$1")"
  printf 'Z:%s' "${p//\//\\}"
}

# The source tree is marked by a .larp-root file, and vodka.exe refuses to
# write game data anywhere below a folder that has one.
below_larp_root() {
  local d
  d="$(abspath "$1")"
  while [[ -n $d && $d != / ]]; do
    if [[ -e $d/.larp-root ]]; then return 0; fi
    d=${d%/*}
  done
  return 1
}

usage() {
  cat <<'EOF'
Usage: run-linux.sh [options] [game_exe_or_folder] [-- extra vodka args]

Runs `vodka.exe run <game> --execute` inside Proton (umu-run). The game is the
Xbox Series title's game_scarlett_master.exe, or the folder that holds it;
without an argument VODKA_GAME_EXE from the config file is used.

Options:
  --setup              run the one-time setup, then launch
  --setup-only         run the one-time setup and exit
  --check              show what is found and what is missing; changes nothing
  --dry-run            bind the title but do not start it (no --execute)
  --print-env          show the environment and the command, then exit
  --console MODEL      series-x (vodka's default) or series-s
  --profile NAME       build to look for under target/: release (default), diag
  --dlss-dir DIR       setup: copy nvngx_dlss.dll (and nvngx_dlssd.dll) from DIR
  --skip-d3dcompiler   setup: do not install the native d3dcompiler_47.dll
  --force-d3dcompiler  setup: install it again even if it is there
  --no-tail            do not stream the log to the terminal
  --no-rt              diagnosis: host ray tracing off (LARP_RT=off: rays trace against
                       an empty structure, so the picture is normal, without RT effects)
  --no-replacements    diagnosis: run without VODKA's replacement shaders (an empty
                       folder: every shader as the layer translates it)
  --safe-gpu           diagnosis, and a fallback: switch off the GPU speed-ups VODKA
                       added of its own (LarpCity has none) and turned on by default:
                       async compute queue, threaded deferred lists, direct alias
                       copies (LARP_ASYNC_COMPUTE=0 LARP_DEFER_LISTS=0
                       LARP_ALIAS_DIRECT=0). A little slower. A variable you set
                       yourself (=1) stays, to put back just that one.
  --safe-data          diagnosis, and a fallback: switch off the speed-ups VODKA added
                       (LarpCity has none) that decide when data reaches the GPU:
                       sending parts of a submission early, skipping uploads of
                       regions judged unchanged, 4 KiB dirty tracking, placement
                       moves, the deferred sweep of retired objects, the unlocked
                       heap feed (LARP_SEND_AS_PREPARED=0 LARP_COLD_SKIP=0
                       LARP_DIRTY_4K=0 LARP_PLACE_MOVE=0 LARP_SWEEP=0
                       LARP_OPT_FEED_UNLOCKED=0). Set one yourself (=1) to put it back.
  --gpu-debug          diagnosis: have vkd3d-proton say what the GPU was doing when it
                       faulted (VKD3D_CONFIG=fault,breadcrumbs VKD3D_DEBUG=info); its
                       report goes to vkd3d.log beside the play log. Slower.
  -h, --help           this text

Arguments after -- go to `vodka.exe run`, after --execute (`-- --card-budget
20000`; a second -- passes arguments on to the title).

Setup makes the prefix, downloads Microsoft's d3dcompiler_47.dll into it (VODKA
compiles helper shaders at start-up that Wine's own compiler cannot; without
them host ray tracing stays off and the picture comes out mostly black) and
copies the DLSS DLLs. A launch runs it by itself when the prefix is missing or
has no Microsoft d3dcompiler_47.dll (--skip-d3dcompiler prevents that). The
Windows runtimes (DLSS and the rest) come from scripts/get-runtimes.ps1 on a
Windows machine, or from any folder that has them.

Config file: ~/.config/vodka/linux.env (or the file VODKA_LINUX_CONFIG names), a
bash file; a variable already in the environment wins over the file. All of
these are optional.

  VODKA_GAME_EXE          game_scarlett_master.exe, or the folder that holds it
  VODKA_EXE               vodka.exe (default: beside this script's folder, or
                          under target/x86_64-pc-windows-msvc/<profile>/)
  PROTONPATH              Proton folder (default: newest GE-Proton 11-16 or
                          later, else Proton Experimental)
  VODKA_HOME              prefix, saves, DLSS DLLs, play.log (~/.local/share/vodka)
  VODKA_CACHE             shader and pipeline caches (~/.cache/vodka)
  VODKA_PREFIX, VODKA_DATA, VODKA_DLSS_DIR, VODKA_LOG
                          each of those on its own
  VODKA_ALLOW_SPARSE=1    let VODKA use reserved (sparse) buffers. Off by
                          default: on NVIDIA + vkd3d-proton they can hang the
                          whole PC (see build_env in this script)
  VODKA_WORKER_STACK_MB   stack of VODKA's own threads (default 64; 0: Rust's)
  VODKA_WRAPPER           command put before umu-run, e.g. "gamemoderun"
  VODKA_COMPAT_TOOLS      more folders (colon separated) holding Proton builds
  VODKA_GPU               nvidia | amd | auto

Any LARP_* variable (LARP_UPSCALER, LARP_FRAME_RATE, ...) reaches vodka.exe.
Saves and settings.ini are under VODKA_DATA; F10 in game opens the settings.
The prefix, saves and caches are not shared with a LarpCity install.
EOF
}

# --------------------------------------------------------------------------
# Configuration
# --------------------------------------------------------------------------

CONFIG_PATH=""
CONFIG_FILE=""

# Sources the config file; variables already set in the environment win.
load_config() {
  CONFIG_PATH="${VODKA_LINUX_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/vodka/linux.env}"
  [[ -f $CONFIG_PATH ]] || return 0
  local -a names=()
  local -A values=()
  local v
  while IFS= read -r v; do
    case $v in
      VODKA_* | LARP_* | PROTON* | WINE* | VKD3D_* | DXVK_* | __GL_* | GAMEID | UMU_* | PRESSURE_VESSEL_* | RUST_MIN_STACK)
        names+=("$v")
        values[$v]=${!v}
        ;;
    esac
  done < <(compgen -e)
  set -a
  # shellcheck source=/dev/null
  source "$CONFIG_PATH" || die "could not read $CONFIG_PATH"
  set +a
  for v in ${names[@]+"${names[@]}"}; do
    export "$v=${values[$v]}"
  done
  CONFIG_FILE=$CONFIG_PATH
}

# Everything that lives outside the source tree, as Linux paths.
resolve_dirs() {
  VODKA_HOME="$(abspath "${VODKA_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/vodka}")"
  VODKA_CACHE="$(abspath "${VODKA_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/vodka}")"
  VODKA_PREFIX="$(abspath "${VODKA_PREFIX:-$VODKA_HOME/pfx}")"
  VODKA_DATA="$(abspath "${VODKA_DATA:-$VODKA_HOME/data}")"
  VODKA_DLSS_DIR="$(abspath "${VODKA_DLSS_DIR:-$VODKA_HOME/dlss}")"
  VODKA_LOG="$(abspath "${VODKA_LOG:-$VODKA_HOME/play.log}")"
  # Where --gpu-debug has vkd3d-proton write its report: beside the play log,
  # so the container sees it the way it sees the log.
  VODKA_VKD3D_LOG="${VODKA_LOG%/*}/vkd3d.log"
  local name
  for name in VODKA_HOME VODKA_CACHE VODKA_PREFIX VODKA_DATA; do
    if below_larp_root "${!name}"; then
      die "$name (${!name}) is inside a source tree (.larp-root); vodka.exe will not write game data there."
    fi
  done
}

# --------------------------------------------------------------------------
# Finding things
# --------------------------------------------------------------------------

# GE-Proton 11-16 and later carry the vkd3d-proton (its dxil-spirv structurizer)
# that VODKA's shader emitter is written for; older builds translate some of
# the title's shaders into SPIR-V that drivers crash on.
ge_proton_fixed() {
  local name=${1##*/}
  [[ $name =~ ^GE-Proton([0-9]+)-([0-9]+)(-|$) ]] || return 1
  local major=$((10#${BASH_REMATCH[1]})) minor=$((10#${BASH_REMATCH[2]}))
  ((major > 11 || (major == 11 && minor >= 16)))
}

# The Proton to use: PROTONPATH, else the newest GE-Proton that ge_proton_fixed
# accepts, else Proton Experimental, else any other build found. Prints its
# folder; status 1 when there is none (or PROTONPATH is no Proton folder).
find_proton() {
  if [[ -n ${PROTONPATH:-} ]]; then
    [[ -f $PROTONPATH/proton ]] || return 1
    printf '%s\n' "$PROTONPATH"
    return 0
  fi
  local -a tool_dirs=() common_dirs=() extra=()
  local root vdf lib dir cand name tier real
  if [[ -n ${VODKA_COMPAT_TOOLS:-} ]]; then
    IFS=: read -r -a extra <<<"$VODKA_COMPAT_TOOLS"
    tool_dirs+=("${extra[@]}")
  fi
  for root in "$HOME/.local/share/Steam" "$HOME/.steam/root" "$HOME/.steam/steam" \
    "$HOME/.var/app/com.valvesoftware.Steam/.local/share/Steam"; do
    [[ -d $root ]] || continue
    tool_dirs+=("$root/compatibilitytools.d")
    common_dirs+=("$root/steamapps/common")
    for vdf in "$root/steamapps/libraryfolders.vdf" "$root/config/libraryfolders.vdf"; do
      [[ -r $vdf ]] || continue
      while IFS= read -r lib; do
        if [[ -d $lib ]]; then common_dirs+=("$lib/steamapps/common"); fi
      done < <(sed -n 's/^[[:space:]]*"path"[[:space:]]*"\([^"]*\)".*/\1/p' "$vdf")
    done
  done
  tool_dirs+=("${VODKA_SYSTEM_COMPAT_TOOLS:-/usr/share/steam/compatibilitytools.d}")

  local -A seen=()
  local -a rows=()
  for dir in "${tool_dirs[@]}"; do
    for cand in "$dir"/*; do
      [[ -f $cand/proton ]] || continue
      real="$(abspath "$cand")"
      if [[ -n ${seen[$real]:-} ]]; then continue; fi
      seen[$real]=1
      name=${cand##*/}
      tier=1
      if ge_proton_fixed "$name"; then tier=3; fi
      rows+=("$tier"$'\t'"$name"$'\t'"$cand")
    done
  done
  for dir in ${common_dirs[@]+"${common_dirs[@]}"}; do
    for cand in "$dir"/Proton*; do
      [[ -f $cand/proton ]] || continue
      real="$(abspath "$cand")"
      if [[ -n ${seen[$real]:-} ]]; then continue; fi
      seen[$real]=1
      name=${cand##*/}
      tier=1
      if [[ $name == "Proton - Experimental" ]]; then tier=2; fi
      rows+=("$tier"$'\t'"$name"$'\t'"$cand")
    done
  done
  ((${#rows[@]} > 0)) || return 1
  local -a sorted
  mapfile -t sorted < <(printf '%s\n' "${rows[@]}" | sort -t $'\t' -k1,1nr -k2,2Vr)
  local t n p
  IFS=$'\t' read -r t n p <<<"${sorted[0]}"
  printf '%s\n' "$p"
}

# "GE-Proton11-16 (vkd3d-1.1-5788-g020fc9441)" for the Proton folder $1.
proton_label() {
  local p=$1 vk=""
  if [[ -r $p/files/lib/wine/vkd3d-proton/version ]]; then
    vk="$(grep -m1 -a -o 'vkd3d-1\.[0-9]*-[0-9]*-g[0-9a-f]*' "$p/files/lib/wine/vkd3d-proton/version" || true)"
  fi
  printf '%s%s' "${p##*/}" "${vk:+ ($vk)}"
}

# Why the Proton in $1 is a poor pick, or nothing: builds older than GE-Proton
# 11-16 (and the stable Protons) have a vkd3d-proton whose shader translation
# crashes or fails on some of the title's shaders.
proton_note() {
  local name=${1##*/}
  if [[ $name == GE-Proton* ]] && ! ge_proton_fixed "$name"; then
    echo "older than GE-Proton 11-16; some of the title's shaders crash or fail with its vkd3d-proton"
  elif [[ $name == UMU-Proton* || $name == "Proton "[0-9]* ]]; then
    echo "an older vkd3d-proton than GE-Proton 11-16 or Proton Experimental; expect shader crashes"
  fi
  return 0
}

find_vodka_exe() {
  local c
  if [[ -n ${VODKA_EXE:-} ]]; then
    if [[ -f $VODKA_EXE ]]; then abspath "$VODKA_EXE"; return 0; fi
    return 1
  fi
  for c in "$SCRIPT_DIR/vodka.exe" "$ROOT/vodka.exe" \
    "${CARGO_TARGET_DIR:-$ROOT/target}/x86_64-pc-windows-msvc/$PROFILE/vodka.exe" \
    "$ROOT/target/x86_64-pc-windows-msvc/$PROFILE/vodka.exe"; do
    if [[ -f $c ]]; then abspath "$c"; return 0; fi
  done
  return 1
}

# The replacement shaders: beside vodka.exe in a release, or where the build
# wrote them (vodka.exe finds those itself only below target/<triple>/<profile>/).
find_shader_dir() {
  local c
  for c in "${EXE%/*}/shader-replace" "$ROOT/target/shader-replace"; do
    if [[ -d $c ]]; then printf '%s\n' "$c"; return 0; fi
  done
  return 1
}

# The game's executable: the argument, else VODKA_GAME_EXE; a folder is searched.
# Status 2: none given. Status 1: not found.
find_game_exe() {
  local given=${GAME_ARG:-${VODKA_GAME_EXE:-${LARP_GAME_EXE:-}}} c
  [[ -n $given ]] || return 2
  if [[ -d $given ]]; then
    for c in "$given/game_scarlett_master.exe" "$given/game/game_scarlett_master.exe"; do
      if [[ -f $c ]]; then abspath "$c"; return 0; fi
    done
    return 1
  fi
  [[ -f $given ]] || return 1
  abspath "$given"
}

# nvidia, amd or unknown, from the PCI vendors of the graphics cards (a PC with
# an NVIDIA card and an AMD iGPU counts as nvidia).
detect_gpu() {
  local g=${VODKA_GPU:-auto} f v nv=0 amd=0
  g=${g,,}
  case $g in
    nvidia | amd) printf '%s\n' "$g"; return 0 ;;
  esac
  for f in /sys/class/drm/card*/device/vendor; do
    [[ -r $f ]] || continue
    v="$(<"$f")"
    case ${v,,} in
      0x10de) nv=1 ;;
      0x1002) amd=1 ;;
    esac
  done
  if ((nv)); then
    echo nvidia
  elif ((amd)); then
    echo amd
  else
    echo unknown
  fi
}

system32() { printf '%s/drive_c/windows/system32' "$VODKA_PREFIX"; }

prefix_ready() { [[ -f $VODKA_PREFIX/system.reg ]]; }

# VODKA compiles nine helper shaders at start-up with D3DCompile (cs_5_1: ray
# tracing's passes, the indirect-draw clamp, copies in the card's memory). Of
# the d3dcompiler_47.dll files a prefix can have (measured with those nine under
# GE-Proton 11-16):
#   Wine's own (vkd3d-shader)  8 compile; rt_COPY's RWByteAddressBuffer.Load4
#                              does not, which leaves host ray tracing off
#   the 2013 build             none: it does not know cs_5_1. It is what the
#                              winetricks inside GE-Proton installs
#   the build below            all nine. It is Microsoft's file as Mozilla
#                              redistributes it (mozilla/fxc2), the one the
#                              d3dcompiler_47 verb of current winetricks pins.
D3DC_URL='https://raw.githubusercontent.com/mozilla/fxc2/master/dll/d3dcompiler_47.dll'
D3DC_SHA256='4432bbd1a390874f3f0a503d45cc48d346abc3a8c0213c289f4b615bf0ee84f3'
D3DC_SHA256_2013='e994847e01a6f1e4cbdc5a864616ac262f67ee4f14db194984661a8d927ab7f4'

# What the prefix's d3dcompiler_47.dll is: wine (Wine's own, a small stand-in),
# outdated (the 2013 build) or native (any other, of megabytes).
d3dcompiler_state() {
  local dll size
  dll="$(system32)/d3dcompiler_47.dll"
  if [[ ! -f $dll ]]; then echo wine; return 0; fi
  size="$(stat -c %s -- "$dll" 2>/dev/null || echo 0)"
  if ((size < 1000000)); then
    echo wine
  elif [[ "$(sha256sum -- "$dll" | cut -d' ' -f1)" == "$D3DC_SHA256_2013" ]]; then
    echo outdated
  else
    echo native
  fi
}

# One line on what the prefix's d3dcompiler_47.dll means for VODKA.
d3dcompiler_note() {
  case "$(d3dcompiler_state)" in
    native) echo "Microsoft's (all of VODKA's helper shaders compile)" ;;
    outdated) echo "the 2013 build: it does not know cs_5_1, so VODKA's helper shaders do not compile (--setup replaces it)" ;;
    *) echo "Wine's own: host ray tracing stays off and the picture comes out mostly black (--setup installs Microsoft's)" ;;
  esac
}

# The build id vodka.exe carries as text (VODKA-BUILD-ID:<commit>-<time>;).
build_id() {
  grep -a -m1 -o 'VODKA-BUILD-ID:[0-9a-f]\{12\}-[0-9]\{14\}' "$1" 2>/dev/null | sed 's/^VODKA-BUILD-ID://' || true
}

# The folders pressure-vessel (the container umu-run starts) has to be told
# about: those given, and anything already in PRESSURE_VESSEL_FILESYSTEMS_RW.
# It shares the home folder and the system folders itself, and refuses some of
# them, so only the others (/mnt/games, /opt/...) are listed.
pv_paths() {
  local -a raw=() out=()
  local item p
  if [[ -n ${PRESSURE_VESSEL_FILESYSTEMS_RW:-} ]]; then
    IFS=: read -r -a raw <<<"$PRESSURE_VESSEL_FILESYSTEMS_RW"
  fi
  for item in "$@"; do
    [[ -n $item ]] || continue
    p="$(abspath "$item")"
    if [[ -f $p ]]; then p=${p%/*}; fi
    raw+=("$p")
  done
  local -A seen=()
  for p in ${raw[@]+"${raw[@]}"}; do
    [[ -n $p && $p != *:* ]] || continue
    case $p in
      / | /home | /home/* | /tmp | /tmp/* | /usr | /usr/* | /var | /var/* | /etc | /etc/* | \
        /run | /run/* | /dev | /dev/* | /proc | /proc/* | /sys | /sys/* | /nix | /nix/*)
        continue
        ;;
    esac
    if [[ -n ${seen[$p]:-} ]]; then continue; fi
    seen[$p]=1
    out+=("$p")
  done
  local IFS=:
  printf '%s\n' "${out[*]:-}"
}

# --------------------------------------------------------------------------
# The environment vodka.exe and Proton run with
# --------------------------------------------------------------------------

build_env() {
  export GAMEID="${GAMEID:-umu-default}"
  export PROTONPATH="$PROTON_DIR"
  # Its own prefix: an exported WINEPREFIX of another tool is not picked up.
  export WINEPREFIX="$VODKA_PREFIX"

  # Saves and caches, as Windows paths. A LarpCity install keeps its own: set
  # VODKA_DATA and VODKA_CACHE to share them (main drops LARP_DATA_DIR and
  # LARP_CACHE_DIR from the environment).
  export LARP_DATA_DIR LARP_CACHE_DIR
  LARP_DATA_DIR="$(to_wine "$VODKA_DATA")"
  LARP_CACHE_DIR="$(to_wine "$VODKA_CACHE")"
  if [[ -z ${LARP_SHADER_REPLACE:-} && -n ${SHADER_DIR:-} ]]; then
    export LARP_SHADER_REPLACE
    LARP_SHADER_REPLACE="$(to_wine "$SHADER_DIR")"
  fi
  # Diagnosis switches (--no-rt, --no-replacements), each to tell whether the
  # part it takes away is what a GPU fault goes with. The warm pipeline manifest
  # keys on these variables, so each new combination starts slowly once.
  if ((NO_RT)); then export LARP_RT=off; fi
  if ((NO_REPLACE)); then
    # An empty folder: every shader then runs as the layer translates it.
    export LARP_SHADER_REPLACE
    LARP_SHADER_REPLACE="$(to_wine "$VODKA_CACHE/no-shader-replace")"
  fi
  # --safe-gpu: three speed-ups VODKA made on 9-10 December (LarpCity has none of
  # them; each is on by default and 0 turns it off). All three work through the
  # queues and lists, where a GPU fault at a scene change would come from. One
  # that is already set stays as it is, to put back just that one.
  if ((SAFE_GPU)); then
    export LARP_ASYNC_COMPUTE="${LARP_ASYNC_COMPUTE:-0}"
    export LARP_DEFER_LISTS="${LARP_DEFER_LISTS:-0}"
    export LARP_ALIAS_DIRECT="${LARP_ALIAS_DIRECT:-0}"
  fi
  # --safe-data: VODKA's own speed-ups of what reaches the GPU and when (none is in
  # LarpCity, which ran an hour on this machine without a GPU fault): a stale,
  # early or torn copy would show as a shader following a garbage pointer. Each
  # is on by default and 0 turns it off; one already set stays, to put it back.
  if ((SAFE_DATA)); then
    export LARP_SEND_AS_PREPARED="${LARP_SEND_AS_PREPARED:-0}"
    export LARP_COLD_SKIP="${LARP_COLD_SKIP:-0}"
    export LARP_DIRTY_4K="${LARP_DIRTY_4K:-0}"
    export LARP_PLACE_MOVE="${LARP_PLACE_MOVE:-0}"
    export LARP_SWEEP="${LARP_SWEEP:-0}"
    export LARP_OPT_FEED_UNLOCKED="${LARP_OPT_FEED_UNLOCKED:-0}"
  fi
  # --gpu-debug: vkd3d-proton's own fault report. With "fault" it says whether the
  # address a shader faulted at was freed (a use-after-free) and what it was;
  # "breadcrumbs" lists the commands the GPU had started. Proton leaves
  # VKD3D_DEBUG alone when it is set (it defaults it to none); the log file is a
  # Windows path, as the DLL reads it inside the prefix.
  if ((GPU_DEBUG)); then
    export VKD3D_DEBUG="${VKD3D_DEBUG:-info}"
    export VKD3D_CONFIG="${VKD3D_CONFIG:+$VKD3D_CONFIG,}fault,breadcrumbs"
    export VKD3D_LOG_FILE
    VKD3D_LOG_FILE="$(to_wine "$VODKA_VKD3D_LOG")"
  fi

  # No reserved (sparse) buffers. On NVIDIA with vkd3d-proton their mapping
  # (UpdateTileMappings -> vkQueueBindSparse) has hit a GPU virtual address
  # failure that took the whole PC down (reported on an RTX 5070 Ti, driver
  # 620.73; LarpCity turns them off under Wine by default). VODKA has no such
  # default, but LARP_RT_WHOLE does the same: ray tracing's structure memory,
  # the positions pool and streamed geometry are made as whole buffers. Any
  # value turns it on, so it is exported only when it is wanted.
  if [[ ${VODKA_ALLOW_SPARSE:-0} == 1 ]]; then
    unset LARP_RT_WHOLE
    warn "VODKA_ALLOW_SPARSE=1: reserved buffers are on; on NVIDIA + vkd3d-proton they have hung whole PCs."
  else
    export LARP_RT_WHOLE=1
  fi

  # vkd3d-proton's DXIL-to-SPIR-V translation can recurse past the 2 MiB a Rust
  # thread gets, in the threads that make pipelines. LarpCity gives those 64 MiB
  # under Wine; VODKA does not yet, so the std default is raised for the whole
  # process (reserved address space only, no memory). A stopgap: RUST_MIN_STACK
  # reaches every thread started without a size of its own.
  local mb=${VODKA_WORKER_STACK_MB:-64}
  if [[ -z ${RUST_MIN_STACK:-} && $mb =~ ^[0-9]+$ ]] && ((mb > 0)); then
    export RUST_MIN_STACK=$((mb * 1024 * 1024))
  fi

  if [[ $GPU == nvidia ]]; then
    # vodka.exe asks D3D12 for its default adapter, so on a PC with an AMD iGPU
    # as well the other GPU has to be out of sight. PROTON_FORCE_NVAPI keeps
    # NVAPI (Reflex, DLSS) on and sets WINE_HIDE_AMD_GPU; the name filters make
    # vkd3d-proton and DXVK offer only the NVIDIA device.
    export PROTON_FORCE_NVAPI="${PROTON_FORCE_NVAPI:-1}"
    export VKD3D_FILTER_DEVICE_NAME="${VKD3D_FILTER_DEVICE_NAME:-NVIDIA}"
    export DXVK_FILTER_DEVICE_NAME="${DXVK_FILTER_DEVICE_NAME:-NVIDIA}"
    # The driver's shader cache, kept apart and never trimmed: VODKA makes
    # over 100,000 pipelines, more than its default size allows.
    export __GL_SHADER_DISK_CACHE="${__GL_SHADER_DISK_CACHE:-1}"
    export __GL_SHADER_DISK_CACHE_SKIP_CLEANUP="${__GL_SHADER_DISK_CACHE_SKIP_CLEANUP:-1}"
    export __GL_SHADER_DISK_CACHE_PATH="${__GL_SHADER_DISK_CACHE_PATH:-$VODKA_CACHE/gl-shader-cache}"
    if [[ -z ${LARP_DLSS_PATH:-} && -f $VODKA_DLSS_DIR/nvngx_dlss.dll ]]; then
      export LARP_DLSS_PATH
      LARP_DLSS_PATH="$(to_wine "$VODKA_DLSS_DIR")"
    fi
  fi

  PV_RW="$(pv_paths "${GAME_EXE:-}" "$EXE" "${SHADER_DIR:-}" "$VODKA_HOME" "$VODKA_CACHE" "$VODKA_PREFIX" \
    "$VODKA_DATA" "$VODKA_DLSS_DIR")"
  if [[ -n $PV_RW ]]; then export PRESSURE_VESSEL_FILESYSTEMS_RW="$PV_RW"; fi
}

# --------------------------------------------------------------------------
# Setup
# --------------------------------------------------------------------------

# Installs the d3dcompiler_47.dll pinned above into the prefix. Not through
# winetricks: the one inside GE-Proton installs the 2013 build (see above).
install_d3dcompiler() {
  local dll tmp sum
  dll="$(system32)/d3dcompiler_47.dll"
  if ((FORCE_D3DC == 0)) && [[ "$(d3dcompiler_state)" == native ]]; then
    say "d3dcompiler_47.dll: already Microsoft's."
    return 0
  fi
  if ! command -v curl >/dev/null 2>&1; then
    warn "curl is needed to download d3dcompiler_47.dll: host ray tracing stays off without it."
    return 0
  fi
  say "Downloading d3dcompiler_47.dll (Microsoft's, from mozilla/fxc2; SHA-256 checked)..."
  tmp="$(mktemp -d -p "$VODKA_CACHE")"
  if ! curl -fsSL --retry 3 --connect-timeout 15 --max-time 180 -o "$tmp/d3dcompiler_47.dll" "$D3DC_URL"; then
    warn "the download of $D3DC_URL failed: host ray tracing stays off."
    rm -rf -- "$tmp"
    return 0
  fi
  sum="$(sha256sum -- "$tmp/d3dcompiler_47.dll" | cut -d' ' -f1)"
  if [[ $sum != "$D3DC_SHA256" ]]; then
    warn "the download has SHA-256 $sum, not $D3DC_SHA256: not installed."
    rm -rf -- "$tmp"
    return 0
  fi
  # The old file is moved aside (once), so a link into Proton is never written through.
  if [[ -e $dll || -L $dll ]]; then mv -n -- "$dll" "$dll.orig" 2>/dev/null || rm -f -- "$dll"; fi
  cp -- "$tmp/d3dcompiler_47.dll" "$dll"
  rm -rf -- "$tmp"
  umu-run reg add 'HKCU\Software\Wine\DllOverrides' /v d3dcompiler_47 /t REG_SZ /d native,builtin /f >/dev/null 2>&1 ||
    warn "could not register the native override for d3dcompiler_47.dll"
  if [[ "$(d3dcompiler_state)" == native ]]; then
    say "d3dcompiler_47.dll: installed."
  else
    warn "d3dcompiler_47.dll is not Microsoft's after the install: host ray tracing may stay off."
  fi
}

copy_dlss() {
  local src=$1 f n=0
  [[ -d $src ]] || die "--dlss-dir: $src is not a folder"
  mkdir -p "$VODKA_DLSS_DIR"
  for f in nvngx_dlss.dll nvngx_dlssd.dll; do
    if [[ -f $src/$f ]]; then
      cp -f -- "$src/$f" "$VODKA_DLSS_DIR/$f"
      say "DLSS: copied $f"
      n=$((n + 1))
    fi
  done
  ((n > 0)) || warn "$src has no nvngx_dlss.dll"
}

do_setup() {
  [[ -n $UMU ]] || die "umu-run not found: install umu-launcher."
  [[ -n $PROTON_DIR ]] || die "no Proton found: install GE-Proton 11-16 or newer (or Proton Experimental), or set PROTONPATH."
  say "Proton: $(proton_label "$PROTON_DIR")"
  local note
  note="$(proton_note "$PROTON_DIR")"
  if [[ -n $note ]]; then warn "${PROTON_DIR##*/}: $note."; fi
  mkdir -p "$VODKA_HOME" "$VODKA_DATA" "$VODKA_DLSS_DIR" "$VODKA_PREFIX" "$VODKA_CACHE/gl-shader-cache"
  build_env
  if ! prefix_ready; then
    say "Creating the Proton prefix at $VODKA_PREFIX (a minute or two)..."
    umu-run cmd /c exit 0
    prefix_ready || die "the prefix was not created at $VODKA_PREFIX"
  fi
  if ((SKIP_D3DC == 0)); then install_d3dcompiler; fi
  if [[ -n $DLSS_SRC ]]; then copy_dlss "$DLSS_SRC"; fi
  if [[ $GPU == nvidia && ! -f $VODKA_DLSS_DIR/nvngx_dlss.dll ]]; then
    say "note: DLSS upscaling needs nvngx_dlss.dll in $VODKA_DLSS_DIR"
    say "      (setup --dlss-dir <folder with it>; scripts/get-runtimes.ps1 downloads it on Windows)."
  fi
  say "Setup done."
}

# --------------------------------------------------------------------------
# --check
# --------------------------------------------------------------------------

do_check() {
  local bad=0 v maps note
  say "VODKA on Linux"
  row "config" "${CONFIG_FILE:-none (${CONFIG_PATH} does not exist)}"
  if [[ -n $EXE ]]; then
    row "vodka.exe" "$EXE${BUILD_ID:+ (build $BUILD_ID)}"
  else
    row "vodka.exe" "MISSING: put the release folder beside scripts/, or build it (see --help)"
    bad=1
  fi
  if [[ -n $SHADER_DIR ]]; then
    row "shader-replace" "$SHADER_DIR"
  elif [[ -n ${LARP_SHADER_REPLACE:-} ]]; then
    row "shader-replace" "LARP_SHADER_REPLACE=$LARP_SHADER_REPLACE"
  else
    row "shader-replace" "MISSING: extract the whole release zip (or build with DXC set)"
    bad=1
  fi
  case $GAME_STATE in
    ok) row "game" "$GAME_EXE" ;;
    unset) row "game" "not set (pass it, or set VODKA_GAME_EXE)" ;;
    *) row "game" "NOT FOUND (${GAME_ARG:-${VODKA_GAME_EXE:-${LARP_GAME_EXE:-}}})"; bad=1 ;;
  esac
  if [[ -n $UMU ]]; then
    row "umu-run" "$UMU (version $("$UMU" --version 2>&1 | sed -n 's/.*version \([0-9][0-9.]*\).*/\1/p;q'))"
  else
    row "umu-run" "MISSING: install umu-launcher"
    bad=1
  fi
  if [[ -n $PROTON_DIR ]]; then
    row "proton" "$(proton_label "$PROTON_DIR")"
    note="$(proton_note "$PROTON_DIR")"
    if [[ -n $note ]]; then row "" "$note"; fi
  else
    row "proton" "MISSING: GE-Proton 11-16+ or Proton Experimental (or set PROTONPATH)"
    bad=1
  fi
  row "gpu" "$GPU$([[ $GPU == nvidia ]] || echo ' (VODKA supports NVIDIA RTX only)')"
  row "prefix" "$VODKA_PREFIX ($(prefix_ready && echo ready || echo 'not created: --setup'))"
  row "d3dcompiler_47" "$(d3dcompiler_note)"
  row "data / saves" "$VODKA_DATA"
  row "caches" "$VODKA_CACHE"
  for v in nvngx_dlss.dll nvngx_dlssd.dll; do
    row "$v" "$([[ -f $VODKA_DLSS_DIR/$v ]] && echo "$VODKA_DLSS_DIR" || echo "not in $VODKA_DLSS_DIR")"
  done
  row "sparse buffers" "$([[ ${VODKA_ALLOW_SPARSE:-0} == 1 ]] && echo "ALLOWED (VODKA_ALLOW_SPARSE=1)" || echo "off (LARP_RT_WHOLE=1)")"
  maps="$(cat /proc/sys/vm/max_map_count 2>/dev/null || echo 0)"
  row "vm.max_map_count" "$maps$( ((maps >= 1000000)) || echo ' (too low: the title maps tens of thousands of views; sysctl -w vm.max_map_count=1048576)')"
  row "ntsync" "$([[ -e /dev/ntsync ]] && echo yes || echo 'no (Proton falls back to fsync/esync)')"
  return "$bad"
}

# --------------------------------------------------------------------------
# Launch
# --------------------------------------------------------------------------

# One argument for a cmd.exe batch file: quoted, and % doubled. (A double quote
# cannot be in it: do_launch has refused those, as this runs in $(...).)
batch_quote() {
  local s=$1
  printf '"%s"' "${s//%/%%}"
}

# After a run: says so when it ended before its first frame.
first_frame_hint() {
  [[ -r $VODKA_LOG ]] || return 0
  grep -aqE 'no frame begun for [0-9]+ s \(frame 1\)' "$VODKA_LOG" || return 0
  grep -aqF 'swap chain: presenting' "$VODKA_LOG" && return 0
  {
    echo "note: vodka.exe ended before its first frame under $(proton_label "$PROTON_DIR")."
    if ! ge_proton_fixed "$PROTON_DIR"; then
      echo "      LarpCity saw Proton Experimental (20261123b) never begin a frame where GE-Proton 11-16+ did:"
      echo "      try PROTONPATH=<GE-Proton 11-16 or newer folder>."
    fi
    echo "      Attach $VODKA_LOG (it can contain your user name) when reporting it."
  } >&2
}

# After a run: when the game reports that the GPU stopped answering, shows what
# the kernel logged since the start ($1, seconds since the epoch). An NVIDIA Xid
# is the driver's own account of what the GPU did: 13 and 31 are faults of a
# shader (a bad address), 79 is the card falling off the bus.
gpu_failure_hint() {
  local since=$1 found="" stamp kept=()
  grep -aqE 'host GPU failure|vodka exited with code -20052705(2[0-9])' "$VODKA_LOG" || return 0
  # The next run empties the logs: a copy of this one's stays beside them, named
  # by the time the run started, so crashes can be compared.
  stamp="$(date -d "@$since" '+%Y%m%d-%H%M%S')"
  if cp -f -- "$VODKA_LOG" "${VODKA_LOG%.log}-gpufail-$stamp.log" 2>/dev/null; then
    kept+=("${VODKA_LOG%.log}-gpufail-$stamp.log")
  fi
  if ((GPU_DEBUG)) && [[ -s $VODKA_VKD3D_LOG ]] &&
    cp -f -- "$VODKA_VKD3D_LOG" "${VODKA_VKD3D_LOG%.log}-gpufail-$stamp.log" 2>/dev/null; then
    kept+=("${VODKA_VKD3D_LOG%.log}-gpufail-$stamp.log")
  fi
  if command -v journalctl >/dev/null 2>&1; then
    found="$(journalctl -k --no-pager --since "$(date -d "@$since" '+%Y-%m-%d %H:%M:%S')" 2>/dev/null |
      grep -a -E 'NVRM: Xid|amdgpu.*(fault|reset|timeout)' | tail -n 4 | cut -c1-210 || true)"
  fi
  {
    echo "note: the GPU stopped answering during this run (the game reports a host GPU failure)."
    if [[ -n $found ]]; then
      echo "      what the kernel logged meanwhile:"
      printf '%s\n' "$found" | sed 's/^/        /'
    else
      echo "      nothing about it in the kernel log (journalctl -k may need more rights: try it as: journalctl -k | grep -i xid)."
    fi
    local more=()
    ((SAFE_GPU)) || more+=(--safe-gpu)
    ((SAFE_DATA)) || more+=(--safe-data)
    ((GPU_DEBUG)) || more+=(--gpu-debug)
    if ((${#more[@]})); then
      echo "      To narrow it down, run it again with ${more[*]} (one at a time; --help says what each does)."
    fi
    echo "      Attach that and $VODKA_LOG when reporting it."
    if ((${#kept[@]})); then
      echo "      Copies kept, as the next run empties the logs: ${kept[*]}"
    fi
  } >&2
}

# After a --gpu-debug run: where vkd3d-proton's report is, and its errors (the
# fault report is among them; a "default" in an info line is not one).
vkd3d_log_hint() {
  ((GPU_DEBUG)) || return 0
  if [[ ! -s $VODKA_VKD3D_LOG ]]; then
    echo "note: --gpu-debug: vkd3d-proton wrote nothing to $VODKA_VKD3D_LOG (it saw no fault, or logging did not take)." >&2
    return 0
  fi
  {
    echo "note: vkd3d-proton's report: $VODKA_VKD3D_LOG ($(wc -l <"$VODKA_VKD3D_LOG") lines). Its errors:"
    grep -a ':err:' "$VODKA_VKD3D_LOG" | grep -a -v 'Failed to wait for Vulkan timeline semaphore' |
      head -n 24 | cut -c1-210 | sed 's/^/        /' || true
  } >&2
}

do_launch() {
  [[ -n $UMU ]] || die "umu-run not found: install umu-launcher."
  [[ -n $PROTON_DIR ]] || die "no Proton found: install GE-Proton 11-16 or newer (or Proton Experimental), or set PROTONPATH."
  [[ -n $EXE ]] || die "vodka.exe not found. Extract the release zip so that scripts/ sits beside vodka.exe, set VODKA_EXE, or build it:
  DXC=<path to dxc> RUSTFLAGS='-C target-cpu=x86-64-v3' cargo xwin build --release --locked -p larp --target x86_64-pc-windows-msvc"
  case $GAME_STATE in
    ok) ;;
    unset) die "no game given: pass game_scarlett_master.exe (or its folder), or set VODKA_GAME_EXE in $CONFIG_PATH." ;;
    *) die "game not found: ${GAME_ARG:-${VODKA_GAME_EXE:-${LARP_GAME_EXE:-}}}" ;;
  esac
  [[ -n $SHADER_DIR || -n ${LARP_SHADER_REPLACE:-} ]] ||
    warn "no shader-replace folder: the title's replacement shaders will be missing."
  if ! prefix_ready; then
    warn "the prefix is not set up (run --setup-only first): umu-run will create it, without Microsoft's d3dcompiler_47."
  elif [[ "$(d3dcompiler_state)" != native ]]; then
    warn "d3dcompiler_47.dll is $(d3dcompiler_note)."
  fi
  local maps note
  maps="$(cat /proc/sys/vm/max_map_count 2>/dev/null || echo 0)"
  if ((maps < 1000000)); then
    warn "vm.max_map_count is $maps: the title maps tens of thousands of views and will crash (sysctl -w vm.max_map_count=1048576)."
  fi
  note="$(proton_note "$PROTON_DIR")"
  if [[ -n $note ]]; then warn "${PROTON_DIR##*/}: $note."; fi

  build_env
  if ((NO_RT)); then warn "--no-rt: host ray tracing is off for this run (diagnosis); a new setting makes the first start slow."; fi
  if ((NO_REPLACE)); then
    warn "--no-replacements: VODKA's replacement shaders are off for this run (diagnosis); some effects may look wrong, and the first start rebuilds their pipelines."
  fi
  if ((SAFE_GPU)); then
    warn "--safe-gpu: async compute, deferred lists and direct alias copies are off for this run; a little slower, and a new setting makes the first start slow."
  fi
  if ((SAFE_DATA)); then
    warn "--safe-data: early sends, cold skip, dirty tracking, placement moves, the deferred sweep and the unlocked feed are off for this run; a little slower, and a new setting makes the first start slow."
  fi
  if ((GPU_DEBUG)); then
    warn "--gpu-debug: vkd3d-proton's report goes to $VODKA_VKD3D_LOG; it slows the run a little, and a new setting makes the first start slow."
  fi

  local -a run_args=(run "$(to_wine "$GAME_EXE")")
  ((DRY_RUN)) || run_args+=(--execute)
  if [[ -n $CONSOLE ]]; then run_args+=(--console "$CONSOLE"); fi
  run_args+=(${PASS[@]+"${PASS[@]}"})

  local -a wrapper=()
  if [[ -n ${VODKA_WRAPPER:-} ]]; then read -r -a wrapper <<<"$VODKA_WRAPPER"; fi
  local -a umu_cmd=(${wrapper[@]+"${wrapper[@]}"} umu-run cmd /c)

  # Everything that goes into the batch file is quoted with ".
  local arg
  for arg in "${run_args[@]}" "$EXE" "$VODKA_LOG" "$VODKA_CACHE"; do
    [[ $arg != *'"'* ]] || die "a double quote cannot go through cmd.exe: $arg"
  done

  if ((PRINT_ENV)); then
    say "game        $GAME_EXE"
    say "vodka.exe   $EXE"
    say "proton      $(proton_label "$PROTON_DIR")"
    say "log         $VODKA_LOG"
    say "vodka args  ${run_args[*]}"
    say "environment:"
    env | grep -E '^(LARP_|VKD3D_|DXVK_|PROTON|WINE|__GL_|RUST_MIN_STACK|GAMEID|PRESSURE_VESSEL)' | sort | sed 's/^/  /'
    printf 'command      '
    printf '%q ' "${umu_cmd[@]}"
    say "<a batch file that runs vodka.exe and writes the log>"
    return 0
  fi

  say "VODKA ${BUILD_ID:+build $BUILD_ID }under $(proton_label "$PROTON_DIR")"
  say "  prefix $VODKA_PREFIX"
  say "  saves  $VODKA_DATA"
  say "  caches $VODKA_CACHE"
  say "  log    $VODKA_LOG"

  mkdir -p "$VODKA_HOME" "$VODKA_DATA" "$VODKA_PREFIX" "$VODKA_CACHE/gl-shader-cache" "${VODKA_LOG%/*}"
  if ((NO_REPLACE)); then mkdir -p "$VODKA_CACHE/no-shader-replace"; fi
  if ((GPU_DEBUG)); then rm -f -- "$VODKA_VKD3D_LOG"; fi
  : >"$VODKA_LOG"
  local log_win
  BATCH="$(mktemp -p "$VODKA_CACHE" vodka-launch.XXXXXX.cmd)"
  trap cleanup EXIT
  log_win="$(to_wine "$VODKA_LOG")"
  # Run from a batch file, as LarpCity does: cmd.exe writes the log and the
  # exit code, whatever the arguments hold.
  {
    echo '@echo off'
    echo "cd /d $(batch_quote "$(to_wine "${EXE%/*}")")"
    printf '%s' "$(batch_quote "$(to_wine "$EXE")")"
    for arg in "${run_args[@]}"; do printf ' %s' "$(batch_quote "$arg")"; done
    echo " > $(batch_quote "$log_win") 2>&1"
    echo 'set VODKA_RC=%ERRORLEVEL%'
    echo "echo [vodka exited with code %VODKA_RC%] >> $(batch_quote "$log_win")"
    echo 'exit /b %VODKA_RC%'
  } >"$BATCH"
  if ((NO_TAIL == 0)); then
    tail -n +1 -f "$VODKA_LOG" &
    TAIL_PID=$!
  fi

  local umu_rc=0 vodka_rc="" started
  started="$(date +%s)"
  "${umu_cmd[@]}" "$(to_wine "$BATCH")" || umu_rc=$?
  sleep 0.3
  vodka_rc="$(sed -n 's/^\[vodka exited with code \(-\{0,1\}[0-9]*\)\].*/\1/p' "$VODKA_LOG" | tail -n 1 | tr -d '\r')"
  cleanup
  first_frame_hint
  gpu_failure_hint "$started"
  vkd3d_log_hint
  if ((umu_rc != 0)); then return "$umu_rc"; fi
  # A Windows exit code can be 0xC0000005 (shown as -1073741819): not a status.
  if [[ -n $vodka_rc && $vodka_rc != 0 ]]; then
    if [[ $vodka_rc =~ ^[0-9]+$ ]] && ((vodka_rc <= 255)); then return "$vodka_rc"; fi
    return 1
  fi
  return 0
}

cleanup() {
  if [[ -n ${TAIL_PID:-} ]]; then
    kill "$TAIL_PID" 2>/dev/null || true
    wait "$TAIL_PID" 2>/dev/null || true
    TAIL_PID=""
  fi
  if [[ -n ${BATCH:-} ]]; then
    rm -f -- "$BATCH"
    BATCH=""
  fi
}

# --------------------------------------------------------------------------
# main
# --------------------------------------------------------------------------

main() {
  local SETUP=0 SETUP_ONLY=0 CHECK=0 DRY_RUN=0 PRINT_ENV=0 NO_TAIL=0 SKIP_D3DC=0 FORCE_D3DC=0
  local NO_RT=0 NO_REPLACE=0 SAFE_GPU=0 SAFE_DATA=0 GPU_DEBUG=0
  local PROFILE=release CONSOLE="" DLSS_SRC="" GAME_ARG=""
  local -a PASS=()
  while (($#)); do
    case $1 in
      -h | --help) usage; return 0 ;;
      --setup) SETUP=1 ;;
      --setup-only) SETUP=1; SETUP_ONLY=1 ;;
      --check) CHECK=1 ;;
      --dry-run) DRY_RUN=1 ;;
      --print-env) PRINT_ENV=1 ;;
      --no-tail) NO_TAIL=1 ;;
      --no-rt) NO_RT=1 ;;
      --no-replacements) NO_REPLACE=1 ;;
      --safe-gpu) SAFE_GPU=1 ;;
      --safe-data) SAFE_DATA=1 ;;
      --gpu-debug) GPU_DEBUG=1 ;;
      --skip-d3dcompiler) SKIP_D3DC=1 ;;
      --force-d3dcompiler) FORCE_D3DC=1 ;;
      --profile | --console | --dlss-dir)
        (($# >= 2)) || usage_error "$1 needs a value"
        case $1 in
          --profile) PROFILE=$2 ;;
          --console) CONSOLE=$2 ;;
          --dlss-dir) DLSS_SRC=$2 ;;
        esac
        shift
        ;;
      --) shift; PASS=("$@"); break ;;
      -*) usage_error "unknown option: $1 (arguments for vodka.exe go after --)" ;;
      *)
        [[ -z $GAME_ARG ]] || usage_error "unexpected argument: $1 (arguments for vodka.exe go after --)"
        GAME_ARG=$1
        ;;
    esac
    shift
  done
  case $CONSOLE in
    "" | series-x | series-s) ;;
    *) usage_error "--console takes series-x or series-s" ;;
  esac
  [[ $PROFILE =~ ^[A-Za-z0-9_-]+$ ]] || usage_error "--profile: bad name '$PROFILE'"

  load_config
  resolve_dirs
  # Where saves and caches go is decided by VODKA_DATA and VODKA_CACHE alone, so
  # that a LarpCity setting in the shell or the config cannot point them at a
  # LarpCity install.
  local name
  for name in LARP_DATA_DIR LARP_CACHE_DIR; do
    if [[ -n ${!name:-} ]]; then
      warn "$name is set and ignored: VODKA_DATA and VODKA_CACHE say where saves and caches go."
      unset "$name"
    fi
  done

  local UMU="" PROTON_DIR="" EXE="" BUILD_ID="" SHADER_DIR="" GAME_EXE="" GAME_STATE="" GPU="" PV_RW=""
  UMU="$(command -v umu-run || true)"
  PROTON_DIR="$(find_proton || true)"
  if [[ -n ${PROTONPATH:-} && -z $PROTON_DIR ]]; then
    warn "PROTONPATH ($PROTONPATH) has no 'proton' file in it"
  fi
  EXE="$(find_vodka_exe || true)"
  if [[ -n $EXE ]]; then
    BUILD_ID="$(build_id "$EXE")"
    SHADER_DIR="$(find_shader_dir || true)"
  fi
  if GAME_EXE="$(find_game_exe)"; then GAME_STATE=ok; else
    case $? in 2) GAME_STATE=unset ;; *) GAME_STATE=missing ;; esac
  fi
  GPU="$(detect_gpu)"
  if [[ $GPU != nvidia ]] && ((CHECK == 0)); then
    warn "no NVIDIA GPU found ($GPU): VODKA supports NVIDIA RTX cards only, so expect crashes."
  fi

  if ((CHECK)); then
    do_check
    return
  fi
  # A launch without Microsoft's d3dcompiler_47.dll leaves host ray tracing off
  # (its copy pass does not compile under Wine's own) and the picture mostly
  # black, so the first launch, or one into an older prefix, sets that up first.
  # --skip-d3dcompiler (or a dry run) leaves it alone.
  if ((SETUP == 0 && SKIP_D3DC == 0 && DRY_RUN == 0 && PRINT_ENV == 0)); then
    if ! prefix_ready || [[ "$(d3dcompiler_state)" != native ]]; then
      say "The prefix is not set up for VODKA yet: doing that first (--skip-d3dcompiler skips it)."
      SETUP=1
    fi
  fi
  if ((SETUP)); then
    do_setup
    ((SETUP_ONLY == 0)) || return 0
  fi
  do_launch
}

# Not run when the file is sourced (the tests do that).
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
