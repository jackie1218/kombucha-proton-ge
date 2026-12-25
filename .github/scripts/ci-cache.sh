#!/usr/bin/env bash
set -euo pipefail

ORAS_VERSION="1.5.0"
ORAS_SHA256="a3f9600ede822fa0eacc1160cb27243c1253f62cf2ddada7bebe203c551e6bb6"

# Submodules that are never used on x86_64 builds (dead GStreamer leftovers or arm64-only).
ALWAYS_SKIP_SUBMODULES=(
    FEX
    libsoup
    graphene
    wayland-protocols
)

# Submodules built into the static vendor-sysroot cache.
VENDOR_SUBMODULES=(
    dav1d
    libxml2
    libxkbcommon
    libpcap
    sbc
    xz
    bzip2
    pipewire
    ffmpeg
    Vulkan-Headers
    SPIRV-Headers
    glslang
    OpenXR-SDK
    piper-phonemize
    piper
    openfst
    kaldi
    vosk-api
    dxvk-nvapi
    dxvk-igdext
    vklayers/pyroveil
    vklayers/Vulkan-Utility-Libraries
    vklayers/low_latency_layer
    vklayers/vkBasalt
)

# Vendor submodules that can be skipped completely in the main proton job when
# vendor-sysroot hits (excludes dav1d for PATENTS.AV1, dxvk-nvapi and
# vklayers/low_latency_layer which protonprep-valve-staging.sh resets).
SKIP_WHEN_VENDOR_CACHED=(
    libxml2
    libxkbcommon
    libpcap
    sbc
    xz
    bzip2
    pipewire
    ffmpeg
    Vulkan-Headers
    SPIRV-Headers
    glslang
    OpenXR-SDK
    piper-phonemize
    piper
    openfst
    kaldi
    vosk-api
    dxvk-igdext
    vklayers/pyroveil
    vklayers/Vulkan-Utility-Libraries
    vklayers/vkBasalt
)

in_list() {
    local needle="$1"
    shift
    local item
    for item in "$@"; do
        [[ "$item" == "$needle" ]] && return 0
    done
    return 1
}

cmd_cleanup_disk() {
    echo ":: Disk usage before cleanup:"
    df -h /

    # Turn off swap file if present (frees ~3-4 GB immediately).
    if [[ -e /mnt/swapfile ]]; then
        sudo swapoff -a 2>/dev/null || true
        sudo rm -f /mnt/swapfile || true
    fi

    # Parallel rm -rf of the largest preinstalled SDKs/caches on ubuntu-24.04 runners.
    # Avoids serial apt-get purge calls (cuts cleanup from 4-7 min down to ~15-20s).
    local dirs=(
        /usr/local/lib/android
        /usr/share/dotnet
        /opt/ghc
        /usr/local/.ghcup
        /opt/hostedtoolcache
        /usr/share/swift
        /usr/share/miniconda
        /usr/local/share/boost
        /usr/local/share/chromium
        /usr/local/lib/node_modules
        /usr/local/share/powershell
        /usr/local/julia*
        /usr/local/aws-cli
        /usr/local/aws-sam-cli
        /usr/share/gradle
        /usr/share/az*
        /opt/az
        /usr/share/sbt
        /usr/share/kotlinc
        /usr/lib/jvm
        /usr/lib/mono
        /opt/google/chrome
        /opt/microsoft/msedge
        /usr/lib/firefox
        /usr/local/share/codeql
    )

    local pids=()
    local d
    for d in "${dirs[@]}"; do
        if [[ -e "$d" ]]; then
            sudo rm -rf "$d" &
            pids+=($!)
        fi
    done
    local pid
    for pid in "${pids[@]}"; do
        wait "$pid" || true
    done

    docker system prune -af --volumes >/dev/null 2>&1 || true

    echo ":: Disk usage after cleanup:"
    df -h /
}

cmd_ensure_oras() {
    export PATH="$HOME/.local/bin:$PATH"
    if command -v oras >/dev/null 2>&1; then
        oras version | sed -n '1p'
        return 0
    fi

    mkdir -p "$HOME/.local/bin"
    local tmpdir
    tmpdir="$(mktemp -d)"

    local tarball="oras_${ORAS_VERSION}_linux_amd64.tar.gz"
    local url="https://github.com/oras-project/oras/releases/download/v${ORAS_VERSION}/${tarball}"
    if ! (
        curl -fsSL --retry 3 -o "$tmpdir/$tarball" "$url" &&
        echo "${ORAS_SHA256}  ${tmpdir}/${tarball}" | sha256sum -c - &&
        tar -xzf "$tmpdir/$tarball" -C "$tmpdir" oras &&
        install -m 0755 "$tmpdir/oras" "$HOME/.local/bin/oras"
    ); then
        rm -rf "$tmpdir"
        return 1
    fi
    rm -rf "$tmpdir"
    if [[ -n "${GITHUB_PATH:-}" ]]; then
        echo "$HOME/.local/bin" >> "$GITHUB_PATH"
    fi
    "$HOME/.local/bin/oras" version | sed -n '1p'
}

cmd_oci_login() {
    cmd_ensure_oras
    if [[ -z "${GITHUB_TOKEN:-}" ]]; then
        echo "::warning::GITHUB_TOKEN not set; skipping GHCR OCI cache login."
        return 1
    fi
    printf '%s\n' "$GITHUB_TOKEN" | oras login ghcr.io -u "${GITHUB_ACTOR:-github-actions}" --password-stdin
}

cmd_compute_keys() {
    local target_arch="${TARGET_ARCH:-x86_64}"
    local steamrt_image
    steamrt_image="$(make --silent --file Makefile.in SRCDIR=. TARGET_ARCH="$target_arch" get-steamrt-image)"

    local repo_lc="${GITHUB_REPOSITORY:-local/kombucha-proton-ge}"
    repo_lc="${repo_lc,,}"
    local oci_repo="ghcr.io/${repo_lc}-cache"

    local sdk_hash
    sdk_hash="$(
        {
            printf 'sdk-v1\n%s\n' "$steamrt_image"
            git ls-tree HEAD -- .github/patches/0001-build-strip-binaries-early.patch
        } | sha256sum | cut -c1-8
    )"

    local vendor_hash
    vendor_hash="$(
        {
            printf 'vendor-v1\n%s\n%s\n' "$target_arch" "$steamrt_image"
            git ls-tree HEAD -- \
                Makefile.in \
                .github/patches/0001-build-strip-binaries-early.patch \
                "${VENDOR_SUBMODULES[@]}"
            git ls-tree -r HEAD -- \
                make \
                vklayers/build-dxvk-nvapi-vkreflex-layer.mk \
                vklayers/build-pyroveil.mk \
                vklayers/build-vulkan-utility-libraries.mk \
                vklayers/build-low_latency_layer.mk \
                vklayers/build-vkbasalt.mk \
                vklayers/build-steam-overlay-wayland.mk \
                vklayers/build-hdr-colorspace.mk \
                vklayers/steam-overlay-wayland \
                vklayers/hdr-colorspace \
                lsteamclient/overlay_bridge \
                patches/pipewire \
                patches/low_latency_layer
        } | sha256sum | cut -c1-16
    )"

    local wine_mono_hash
    wine_mono_hash="$(
        {
            printf 'wine-mono-v1\n%s\n%s\n' "$target_arch" "$steamrt_image"
            git ls-tree HEAD -- .github/patches/0001-build-strip-binaries-early.patch
            git ls-tree -r HEAD -- patches/wine-mono
        } | sha256sum | cut -c1-16
    )"

    local fonts_hash
    fonts_hash="$(
        {
            printf 'fonts-v1\n%s\n' "$steamrt_image"
            git ls-tree -r HEAD -- fonts
        } | sha256sum | cut -c1-16
    )"

    local contrib_hash
    contrib_hash="$(
        {
            printf 'contrib-v1\n%s\n' "$target_arch"
            git show HEAD:patches/wine-mono/source.conf
            git show HEAD:Makefile.in | grep -E '^(GECKO_VER|XALIA_VER|XRANDR_VER)[[:space:]]*:?='
        } | sha256sum | cut -c1-16
    )"

    cat <<EOF
steamrt_image=${steamrt_image}
oci_repo=${oci_repo}
ccache_tag=ccache-${target_arch}-${sdk_hash}
vendor_tag=vendor-${target_arch}-${vendor_hash}
wine_mono_tag=wine-mono-${target_arch}-${wine_mono_hash}
fonts_tag=fonts-${fonts_hash}
contrib_tag=contrib-${target_arch}-${contrib_hash}
EOF
}

cmd_oci_exists() {
    local ref="$1"
    export PATH="$HOME/.local/bin:$PATH"
    oras manifest fetch "$ref" >/dev/null 2>&1
}

cmd_oci_push() {
    local ref="$1"
    local archive="$2"
    export PATH="$HOME/.local/bin:$PATH"
    local dir base
    dir="$(dirname "$archive")"
    base="$(basename "$archive")"
    (
        cd "$dir"
        oras push "$ref" \
            --annotation "org.opencontainers.image.source=https://github.com/${GITHUB_REPOSITORY}" \
            "${base}:application/zstd"
    )
}

cmd_oci_pull_extract() {
    local ref="$1"
    local dest_dir="$2"
    export PATH="$HOME/.local/bin:$PATH"

    local tmpdir
    tmpdir="$(mktemp -d)"

    if ! oras pull -o "$tmpdir" "$ref"; then
        rm -rf "$tmpdir"
        return 1
    fi

    local archive
    archive="$(find "$tmpdir" -maxdepth 2 -type f -name '*.tar.zst' | sed -n '1p')"
    if [[ -z "$archive" ]]; then
        echo "::warning::No .tar.zst archive found in OCI artifact $ref"
        rm -rf "$tmpdir"
        return 1
    fi

    mkdir -p "$dest_dir"
    local rc=0
    tar -I 'zstd -d -T0' -xf "$archive" -C "$dest_dir" || rc=$?
    rm -rf "$tmpdir"
    return "$rc"
}

cmd_submodules() {
    local mode="$1"
    local jobs="${SUBMODULE_JOBS:-$(nproc)}"
    (( jobs < 8 )) && jobs=8

    local all_gitlinks=()
    mapfile -t all_gitlinks < <(git ls-files --stage | awk '$1 == "160000" {print $4}')

    local selected=()
    local m
    case "$mode" in
        vendor)
            for m in "${VENDOR_SUBMODULES[@]}"; do
                if in_list "$m" "${all_gitlinks[@]}"; then
                    selected+=("$m")
                fi
            done
            if [[ "${INCLUDE_FONTS:-0}" == "1" ]] && in_list "fonts/liberation-fonts" "${all_gitlinks[@]}"; then
                selected+=("fonts/liberation-fonts")
            fi
            ;;
        fonts-only)
            if in_list "fonts/liberation-fonts" "${all_gitlinks[@]}"; then
                selected+=("fonts/liberation-fonts")
            fi
            ;;
        active)
            for m in "${all_gitlinks[@]}"; do
                if in_list "$m" "${ALWAYS_SKIP_SUBMODULES[@]}" || in_list "$m" "${SKIP_WHEN_VENDOR_CACHED[@]}"; then
                    continue
                fi
                selected+=("$m")
            done
            ;;
        full-x86_64)
            for m in "${all_gitlinks[@]}"; do
                if in_list "$m" "${ALWAYS_SKIP_SUBMODULES[@]}"; then
                    continue
                fi
                selected+=("$m")
            done
            ;;
        *)
            echo "Unknown submodule mode: $mode" >&2
            exit 1
            ;;
    esac

    echo ":: Initializing ${#selected[@]} submodules (mode=${mode}, jobs=${jobs})..."
    git submodule update --init --filter=tree:0 --recursive --jobs "$jobs" -- "${selected[@]}"
}

cmd="${1:-}"
shift || true
case "$cmd" in
    cleanup-disk)     cmd_cleanup_disk "$@" ;;
    ensure-oras)      cmd_ensure_oras "$@" ;;
    oci-login)        cmd_oci_login "$@" ;;
    compute-keys)     cmd_compute_keys "$@" ;;
    oci-exists)       cmd_oci_exists "$@" ;;
    oci-push)         cmd_oci_push "$@" ;;
    oci-pull-extract) cmd_oci_pull_extract "$@" ;;
    submodules)       cmd_submodules "$@" ;;
    *)
        echo "Usage: $0 {cleanup-disk|ensure-oras|oci-login|compute-keys|oci-exists|oci-push|oci-pull-extract|submodules}" >&2
        exit 1
        ;;
esac
