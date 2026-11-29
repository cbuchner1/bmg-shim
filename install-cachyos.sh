#!/bin/bash
# Standalone CachyOS installer for the ANV Vulkan H.265 shim.
#
#   sudo ./docker/install-cachyos.sh
#   sudo ./docker/install-cachyos.sh --version 26.3.1
#   sudo ./docker/install-cachyos.sh --so /path/libvulkan_intel.so
#   sudo ./docker/install-cachyos.sh --restore
#
# On a fresh CachyOS it installs the build dependencies, clones the matching
# Mesa tag, applies the matching patch from patches/, builds
# libvulkan_intel.so and installs it over /usr/lib/libvulkan_intel.so.
# No container is required; the container workflow is only a verification.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -d "$SCRIPT_DIR/patches" ]; then
  ROOT="$SCRIPT_DIR"
elif [ -d "$SCRIPT_DIR/../patches" ]; then
  ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
else
  ROOT="$SCRIPT_DIR"
fi

VERSION=""
PATCH=""
SO=""
PREFIX="/usr/lib"
NO_DEPS=0
MODE="build"

while [ $# -gt 0 ]; do
  case "$1" in
    --build)   MODE="build"; shift ;;
    --version) VERSION="$2"; shift 2 ;;
    --patch)   PATCH="$2"; shift 2 ;;
    --so)      SO="$2"; MODE="install"; shift 2 ;;
    --prefix)  PREFIX="$2"; shift 2 ;;
    --no-deps) NO_DEPS=1; shift ;;
    --restore) MODE="restore"; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

TARGET="${PREFIX}/libvulkan_intel.so"
BACKUP="${TARGET}.bmg-shim.bak"

run_root() {
  if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi
}

if [ "$MODE" = "restore" ]; then
  [ -f "$BACKUP" ] || { echo "no backup at $BACKUP" >&2; exit 1; }
  run_root install -m 0644 "$BACKUP" "$TARGET"
  run_root ldconfig
  echo "restored $TARGET"
  exit 0
fi

if [ "$MODE" = "build" ]; then
  # Normalize a Mesa version for comparison: an -rcN suffix sorts before
  # the final release ("26.3.1-rc1" < "26.3.1").
  version_key() {
    case "$1" in
      *-rc*) printf '%s~rc%s\n' "${1%-rc*}" "${1##*-rc}" ;;
      *)     printf '%s\n' "$1" ;;
    esac
  }

  # Extract the Mesa version from a patch filename.
  version_from_patch() {
    basename "$1" | sed -E 's/^anv-va-h265-shim-mesa-(.*)-[0-9]{4}-[0-9]{2}-[0-9]{2}\.patch$/\1/'
  }

  # All published patch versions, ordered oldest -> newest.
  patch_versions() {
    local p v
    for p in "$ROOT"/patches/anv-va-h265-shim-mesa-*.patch; do
      [ -f "$p" ] || continue
      v="$(version_from_patch "$p")"
      printf '%s %s\n' "$(version_key "$v")" "$v"
    done | sort -V | awk '{print $2}'
  }

  find_patch_for_version() {
    local v="$1" p
    for p in "$ROOT"/patches/anv-va-h265-shim-mesa-*.patch; do
      [ -f "$p" ] || continue
      if [ "$(version_from_patch "$p")" = "$v" ]; then
        printf '%s\n' "$p"
        return 0
      fi
    done
    return 1
  }

  latest_patch_version() {
    patch_versions | tail -1
  }

  # Greatest published version <= the requested one.
  closest_previous_patch() {
    local installed="$1" installed_key best="" v vk
    installed_key="$(version_key "$installed")"
    for v in $(patch_versions); do
      vk="$(version_key "$v")"
      if [ "$(printf '%s\n%s\n' "$vk" "$installed_key" | sort -V | tail -1)" = "$installed_key" ]; then
        best="$v"
      fi
    done
    printf '%s\n' "$best"
  }

  # Exact match, else closest previous; if none, the oldest published patch.
  select_patch_version() {
    local candidate="$1" selected=""
    if [ -n "$candidate" ]; then
      if [ -n "$(find_patch_for_version "$candidate")" ]; then
        selected="$candidate"
      else
        selected="$(closest_previous_patch "$candidate")"
        if [ -z "$selected" ]; then
          selected="$(patch_versions | sed -n '1p')"
          echo "WARNING: no patch for Mesa $candidate; it is older than every published patch." >&2
          echo "         using the oldest published patch ($selected)." >&2
        else
          echo "WARNING: no exact patch for Mesa $candidate;" >&2
          echo "         using the closest previous patch ($selected)." >&2
        fi
      fi
    else
      selected="$(latest_patch_version)"
      echo "WARNING: could not detect the installed Mesa version;" >&2
      echo "         using the latest published patch ($selected)." >&2
    fi
    printf '%s\n' "$selected"
  }

  if [ "$NO_DEPS" -eq 0 ]; then
    echo "== refreshing package databases =="
    run_root pacman -Syu --noconfirm
    echo "== installing build dependencies =="
    run_root pacman -S --needed --noconfirm \
      base-devel git meson ninja \
      python python-mako python-yaml python-packaging python-setuptools \
      glslang libva libdrm vulkan-headers vulkan-icd-loader \
      wayland wayland-protocols libx11 libxext libxshmfence libxcb \
      libxrandr xcb-util-keysyms libelf expat flex bison llvm clang \
      pkgconf spirv-llvm-translator vulkan-intel
  fi

  # Match the installed Vulkan ICD first; fall back to the Mesa package.
  # Strip only the Arch pkgrel (last -N or -N.N), so -rc tags survive.
  INSTALLED_MESA=""
  for pkg in vulkan-intel mesa; do
    v="$(pacman -Q "$pkg" 2>/dev/null | awk '{print $2}' | sed -E 's/^[0-9]+://; s/-[0-9]+(\.[0-9]+)?$//' || true)"
    if [ -n "$v" ]; then INSTALLED_MESA="$v"; break; fi
  done

  if [ -z "$VERSION" ]; then
    VERSION="$(select_patch_version "$INSTALLED_MESA")"
  elif [ -z "$PATCH" ] && [ -z "$(find_patch_for_version "$VERSION")" ]; then
    VERSION="$(select_patch_version "$VERSION")"
  fi
  [ -n "$VERSION" ] || { echo "no Mesa version selected" >&2; exit 1; }

  if [ -z "$PATCH" ]; then
    PATCH="$(find_patch_for_version "$VERSION")"
  fi
  [ -f "$PATCH" ] || { echo "patch not found for Mesa $VERSION; use --version or --patch" >&2; exit 1; }

  BUILD_DIR="$(mktemp -d)"
  trap 'rm -rf "$BUILD_DIR"' EXIT
  echo "== cloning mesa-${VERSION} =="
  git clone --depth 1 --branch "mesa-${VERSION}" \
    https://gitlab.freedesktop.org/mesa/mesa.git "$BUILD_DIR/mesa"
  cd "$BUILD_DIR/mesa"
  git apply "$PATCH"

  meson setup build \
    -Dbuildtype=release -Dwerror=false -Degl=disabled \
    -Dgallium-drivers= -Dgbm=disabled -Dglx=disabled \
    -Dplatforms=x11,wayland -Dvideo-codecs=all -Dvulkan-drivers=intel
  ninja -C build src/intel/vulkan/libvulkan_intel.so
  SO="$BUILD_DIR/mesa/build/src/intel/vulkan/libvulkan_intel.so"
fi

[ -f "$SO" ] || { echo "no .so to install" >&2; exit 1; }

echo "== package =="; pacman -Q vulkan-intel 2>/dev/null || true
if [ -f "$TARGET" ] && [ ! -f "$BACKUP" ]; then
  run_root cp -a "$TARGET" "$BACKUP"
fi
run_root install -m 0644 "$SO" "$TARGET"
run_root ldconfig
echo "== installed =="
sha256sum "$TARGET"
echo "Rollback: sudo $0 --restore"
