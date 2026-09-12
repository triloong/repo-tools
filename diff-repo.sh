#!/bin/bash

set -e
set -o pipefail
set -u

shopt -s extglob

cat_file() {
    local file="$1"
    local decompressor="cat"

    if [ ! -e "$file" ]; then
        return 0
    fi

    case "$file" in
        *.gz) decompressor="zcat" ;;
        *.bz2) decompressor="bzcat" ;;
        *.xz) decompressor="xzcat" ;;
        *.zst) decompressor="zstdcat" ;;
        *) echo "Unknown compression for file: $file" >&2; exit 1 ;;
    esac
    "$decompressor" "$file"
}

declare -A ref_src_package_versions=()
declare -A new_src_package_versions=()

handling_ref=1

is_multi_version_package() {
    local pkg="$1"
    case "$pkg" in
        linux) return 0 ;;
        linux-signed-*) return 0 ;;
        *) return 1 ;;
    esac
}

parse_source() {
    local file="$1"
    local is_ref="$2"
    local pkg
    local ver
    if [[ "$is_ref" != "$handling_ref" ]]; then
        if [[ "$is_ref" = "0" ]]; then
            handling_ref=0
        else
            echo "Error: reference and new source parsing out of order" >&2
            exit 1
        fi
    fi
    while IFS=$'\037' read -r pkg ver; do
        local pkg_key="$pkg"
        if is_multi_version_package "$pkg"; then
            pkg_key="${pkg}_${ver}"
        fi
        if [[ "$is_ref" = "1" ]]; then
            if [[ -n "${ref_src_package_versions[$pkg_key]:-}" ]]; then
                echo "Duplicate source package $pkg in reference sources file $file" >&2
                exit 1
            fi
            ref_src_package_versions[$pkg_key]="$ver"
        else
            if [[ -z "${ref_src_package_versions[$pkg_key]-}" ]]; then
                echo "new source ${pkg} ${ver}"
                ref_src_package_versions[$pkg_key]="taken"
            elif [[ "${ref_src_package_versions[$pkg_key]}" = "taken" ]] || [[ "${ref_src_package_versions[$pkg_key]}" = "same" ]]; then
                echo "Duplicate source package $pkg in sources file $file" >&2
                exit 1
            elif [[ "${ref_src_package_versions[$pkg_key]}" != "$ver" ]]; then
                echo "update source ${pkg} ${ref_src_package_versions[$pkg_key]} ${ver}"
                ref_src_package_versions[$pkg_key]="taken"
            else
                ref_src_package_versions[$pkg_key]="same"
            fi
            new_src_package_versions[$pkg_key]="$ver"
        fi
    done < <(cat_file "$file" | grep-dctrl -v -X -F "Extra-Source-Only" "yes" | tbl-dctrl --no-heading -d $'\037' -c 'Package' -c 'Version')
}

deleted_sources() {
    for pkg in "${!ref_src_package_versions[@]}"; do
        if [[ ${ref_src_package_versions[$pkg]} != "taken" ]] && [[ ${ref_src_package_versions[$pkg]} != "same" ]] ; then
            echo "delete source ${pkg%_*} ${ref_src_package_versions[$pkg]}"
        fi
    done
}

declare -A ref_src_package_binNMU=()
declare -A new_src_package_binNMU=()

parse_packages() {
    local file="$1"
    local is_ref="$2"
    local pkg src ver arch

    if [[ "$is_ref" != "$handling_ref" ]]; then
        if [[ "$is_ref" = "0" ]]; then
            handling_ref=0
        else
            echo "Error: reference and new source parsing out of order" >&2
            exit 1
        fi
    fi

    while IFS=$'\037' read -r pkg src ver arch; do
        if [[ -z "$src" ]]; then
            src="$pkg"
        fi
        local binver="$ver"
        local srcver
        if [[ "$src" = *" "* ]]; then
            srcver="${src#* (}"
            srcver="${srcver%)}"
            src="${src%% *}"
        else
            srcver="${ver%"+b"+([0-9])}"
        fi
        local binNMU="0"
        if [[ "$ver" = *"+b"+([0-9]) ]]; then
            binNMU="${ver##*"+b"}"
        fi
        local src_key="$src"
        if is_multi_version_package "$src"; then
            src_key="${src}_${srcver}"
        fi
        if [[ "$is_ref" = "1" ]]; then
            if [[ -z "${ref_src_package_versions[$src_key]-}" ]]; then
                echo "Source package $src for binary package $pkg not found in reference sources file" >&2
                exit 1
            elif [[ "${ref_src_package_versions[$src_key]}" != "$srcver" ]]; then
                echo "Source package $src version mismatch for binary package $pkg: ${ref_src_package_versions[$src_key]} vs $srcver" >&2
                exit 1
            fi
            if [[ "${arch}" = "all" ]]; then
                continue
            fi
            local key="${src_key}:${arch}"
            if [[ -n "${ref_src_package_binNMU[$key]-}" ]] && [[ "${ref_src_package_binNMU[$key]}" != "$binNMU" ]]; then
                echo "Inconsistent binNMU for source package $src in reference packages file: ${ref_src_package_binNMU[$key]} vs ${pkg}_$binver" >&2
                exit 1
            fi
            ref_src_package_binNMU[$key]="$binNMU"
        else
            if [[ -z "${new_src_package_versions[$src_key]-}" ]]; then
                echo "Source package $src for binary package $pkg not found in new sources file" >&2
                exit 1
            elif [[ "${new_src_package_versions[$src_key]}" != "$srcver" ]]; then
                echo "Source package $src version mismatch for binary package $pkg: ${new_src_package_versions[$src_key]} vs $srcver" >&2
                exit 1
            fi
            if [[ "${arch}" = "all" ]]; then
                continue
            fi
            local key="${src_key}:${arch}"
            if [[ -n "${new_src_package_binNMU[$key]-}" ]] && [[ "${new_src_package_binNMU[$key]}" != "$binNMU" ]]; then
                echo "Inconsistent binNMU for source package $src in new packages file: ${new_src_package_binNMU[$key]} vs ${pkg}_$binver" >&2
                exit 1
            fi
            new_src_package_binNMU[$key]="$binNMU"
            if [[ "${ref_src_package_versions[$src_key]}" != "same" ]]; then
                continue
            fi
            if [[ "${ref_src_package_binNMU[$key]}" != "$binNMU" ]]; then
                echo "binNMU ${arch} ${src} ${srcver} ${ref_src_package_binNMU[$key]} $binNMU"
                ref_src_package_binNMU[$key]="$binNMU"
            fi
        fi
    done < <(cat_file "$file" | tbl-dctrl --no-heading -d $'\037' -c 'Package' -c 'Source' -c 'Version' -c 'Architecture')
}

download_file(){
    local url="$1"
    local path="$2"
    local dest="$3"

    local curl_opts=(
        --silent
        --show-error
        --fail
        --location
        --retry 5
        --retry-connrefused
        --remote-time
        --create-dirs
        --output "$dest/$path.tmp"
    )
    if [ -e "$dest/$path" ]; then
        curl_opts+=(--time-cond "$dest/$path")
    fi
    echo "Trying to download $url/$path to $dest/$path" >&2
    if curl "${curl_opts[@]}" "$url/$path"; then
        if [ -e "$dest/$path.tmp" ]; then
            mv "$dest/$path.tmp" "$dest/$path"
        fi
    	echo "$url/$path unchanged" >&2
    else
        local rc=$?
        rm -f "$dest/$path.tmp"
        if [ $rc -eq 22 ]; then
	    echo "$url/$path removed on upstream, removing ours" >&2
            rm -f "$dest/$path"
            rc=0
        fi
        return $rc
    fi
}

download_release(){
    local repo_url="$1"
    local suite="$2"
    local dest_dir="$3"

    download_file "$repo_url/dists" "${suite}/Release" "$dest_dir"
}

download_packages(){
    local repo_url="$1"
    local suite="$2"
    local component="$3"
    local arch="$4"
    local ext="$5"
    local dest_dir="$6"

    if [ "$arch" = "source" ]; then
        local file_url="${component}/source/Sources${ext}"
    else
        local file_url="${component}/binary-${arch}/Packages${ext}"
    fi

    local release_file="${dest_dir}/${suite}/Release"
    if ! grep "$file_url\$" "$release_file" >/dev/null 2>&1; then
        echo "$file_url not found in $release_file, removing ours" >&2
        rm -f "${dest_dir}/${file_url}"
        return 0
    fi
    download_file "$repo_url/dists" "${suite}/$file_url" "$dest_dir"
}

download_repo() {
    local repo_url="$1"
    local suites="$2"
    local components="$3"
    local archs="$4"
    local dest_dir="$5"
    local ext="$6"

    for suite in $suites; do
        if ! download_release "$repo_url" "$suite" "$dest_dir"; then
            rm -rf "${dest_dir}/${suite}"
            continue
        fi
        for arch in $archs; do
            for component in $components; do
                download_packages "$repo_url" "$suite" "$component" "$arch" "$ext" "$dest_dir"
                if [ "$arch" != "source" ]; then
                    download_packages "$repo_url" "$suite" "$component/debian-installer" "$arch" "$ext" "$dest_dir"
                fi
            done
        done
    done
}

handle_repo() {
    local repo_url="$1"
    local suites="$2"
    local is_ref="$3"
    local components="main debian-installer contrib"
    local archs="amd64 arm64"
    local ext=".xz"
    dest_dir="dist-files/${repo_url##*/}"
    mkdir -p "$dest_dir"
    download_repo "$repo_url" "$suites" "$components" "$archs source" "$dest_dir" "$ext"

    for suite in $suites; do
        for component in $components; do
            for arch in source $archs; do
                if [ "$arch" = "source" ]; then
                    parse_source "${dest_dir}/${suite}/${component}/source/Sources${ext}" "$is_ref"
                else
                    parse_packages "${dest_dir}/${suite}/${component}/binary-${arch}/Packages${ext}" "$is_ref"
                    parse_packages "${dest_dir}/${suite}/${component}/debian-installer/binary-${arch}/Packages${ext}" "$is_ref"
                fi
            done
        done
    done
}

if [ "$#" -lt 3 ]; then
    echo "Usage: $0 <codename> <url1> <url2>" >&2
    exit 1
fi
codename="$1"
url1="$2"
url2="$3"
handle_repo  "$url1" "$codename" "1"
handle_repo  "$url2" "$codename" "0"
deleted_sources
