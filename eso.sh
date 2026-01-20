#!/bin/bash

set -e
set -o pipefail
set -u

shopt -s extglob

source_list=()
package_list=()
ref_package_list=()

exec </dev/null

parse_input() {
    local src=0;
    while [ "$#" -gt 0 ]; do
        if [ "$1" = "." ]; then
            src=$((src + 1 ))
        elif [ "$src" -eq 0 ]; then
            package_list+=("$1")
        elif [ "$src" -eq 1 ]; then
            source_list+=("$1")
        else
            ref_package_list+=("$1")
        fi
        shift
    done
}

cat_file() {
    local file="$1"
    local decompressor="cat"

    case "$file" in
        *.gz) decompressor="zcat" ;;
        *.bz2) decompressor="bzcat" ;;
        *.xz) decompressor="xzcat" ;;
        *.zst) decompressor="zstdcat" ;;
        *) echo "Unknown compression for file: $file" >&2; exit 1 ;;
    esac
    "$decompressor" "$file"
}

declare -A source_versions
declare -A source_ma_same
declare -A ref_package_versions=()

parse_input "$@"

for src in "${source_list[@]}"; do
    while IFS=$'\037' read -r pkg ver; do
        if [[ -z "${source_versions[$pkg]-}" ]] || dpkg --compare-versions "${source_versions[$pkg]}" lt "$ver"; then
            source_versions[$pkg]="$ver"
            source_ma_same[$pkg]=0
        fi
    done < <(cat_file "$src" | tbl-dctrl --no-heading -d $'\037' -c 'Package' -c 'Version')
done

for pkgl in "${package_list[@]}"; do
    while IFS=$'\037' read -r pkg src ver ma; do
        if [[ -z "$src" ]]; then
            src="$pkg"
        fi
        if [[ "$src" = *" "* ]]; then
            ver="${src#* (}"
            ver="${ver%)}"
            src="${src%% *}"
        else
            ver="${ver%+b+([0-9])}"
        fi
        if [[ -z "${source_versions[$pkg]-}" ]] || dpkg --compare-versions "${source_versions[$pkg]}" lt "$ver"; then
            source_versions[$pkg]="$ver"
            source_ma_same[$pkg]=0
        fi
        if [[ "${source_versions[$pkg]}" != "$ver" ]]; then
            continue
        fi
        if [[ "$ma" == "same" ]]; then
            source_ma_same[$pkg]=1
        fi
    done < <(cat_file "$pkgl" | tbl-dctrl --no-heading -d $'\037' -c 'Package' -c 'Source' -c 'Version' -c 'Multi-Arch')
done

for pkgl in "${ref_package_list[@]}"; do
    while IFS=$'\037' read -r pkg ver; do
        if [[ -z "${ref_package_versions[$pkg]-}" ]] || dpkg --compare-versions "${ref_package_versions[$pkg]}" lt "$ver"; then
            ref_package_versions[$pkg]="$ver"
        fi
    done < <(cat_file "$pkgl" | tbl-dctrl --no-heading -d $'\037' -c 'Package' -c 'Version')
done

declare -A needs_rebuild_source_versions
declare -A needs_rebuild_source_deps
declare -A needs_rebuild_source_binNMU
declare -A needs_rebuild_source_refver

for pkgl in "${package_list[@]}"; do
    while IFS=$'\037' read -r pkg src ver arch bu; do
        if [[ -z "$src" ]]; then
            src="$pkg"
        fi
        binver="$ver"
        if [[ "$src" = *" "* ]]; then
            ver="${src#* (}"
            ver="${ver%)}"
            src="${src%% *}"
        else
            ver="${ver%+b+([0-9])}"
        fi
        if [[ "$arch" = "all" ]]; then
            continue
        fi
        if [[ -z "$bu" ]]; then
            continue
        fi
        if [[ ! -v source_versions[$src] ]] ; then
            echo "Source package $src for binary package $pkg not found" >&2
            exit 1
        fi
        if [[ "${source_ma_same[$src]}" = "1" ]]; then
            arch="any"
        fi
        binNMU="0"
        if [[ "$binver" = *"+b"+([0-9]) ]]; then
            binNMU="${binver##*"+b"}"
        fi
        key="${src}:${arch}"
        if [[ -z "${needs_rebuild_source_versions[$key]-}" ]] || dpkg --compare-versions "${needs_rebuild_source_versions[$key]}" lt "$ver" || ( dpkg --compare-versions "${needs_rebuild_source_versions[$key]}" eq "$ver" && [[ ${needs_rebuild_source_binNMU[$key]:-0} -lt "$binNMU" ]] ); then
            needs_rebuild_source_versions[$key]="$ver"
            needs_rebuild_source_deps[$key]=""
            needs_rebuild_source_binNMU[$key]=""
            needs_rebuild_source_refver[$key]=""
        fi
        declare -a bu_list=()
        IFS=',' read -ra bu_list <<< "$bu"
        for dep in "${bu_list[@]}"; do
            dep="${dep##*( )}"
            dep_name="${dep%% *}"
            dep_ver="${dep#* }"
            if [[ "$dep_ver" != "(= "*")" ]]; then
                echo "Bad Built-Using format in package $pkg: $dep" >&2
                exit 1
            fi
            dep_ver="${dep_ver#(= }"
            dep_ver="${dep_ver%)}"
            if dpkg --compare-versions "$dep_ver" lt "${source_versions[$dep_name]}"; then
                needs_rebuild_source_deps[$key]="${needs_rebuild_source_deps[$key]-} $dep_name/$dep_ver"
                needs_rebuild_source_binNMU[$key]="$binNMU"
                needs_rebuild_source_refver[$key]="${ref_package_versions[$pkg]-}"
            fi
        done
    done < <(cat_file "$pkgl" | tbl-dctrl --no-heading -d $'\037' -c 'Package' -c 'Source' -c 'Version' -c 'Architecture' -c 'Built-Using')
done

declare -A extra_dep=(
    ["binutils"]="binutils"
    ["dpkg"]="dpkg-dev"
    ["glibc"]="libc-bin"
    ["perl"]="perl-base"
)

for key in "${!needs_rebuild_source_versions[@]}"; do
    src="${key%%:*}"
    arch="${key#*:}"

    case "$src" in
        debian-installer* | \
        linux | \
        grub-*-signed* | \
        linux-*-signed* | \
        shim-*-signed* | \
        fwupd-*-signed* | \
        systemd-boot-efi*-signed* | \
        gcc-*cross* | binutils-*cross* )
            continue
            ;;
    esac

    ver="${needs_rebuild_source_versions[$key]}"
    deps="${needs_rebuild_source_deps[$key]}"
    declare -a dep_list=()
    declare -A dep_hash=()
    IFS=' ' read -ra dep_list <<< "$deps"
    for dep in "${dep_list[@]}"; do
        dep_hash[$dep]=1
    done
    if [ "${#dep_hash[@]}" -gt 0 ]; then
        dep_str=""
        extra_dep_str=""
        for dep in "${!dep_hash[@]}"; do
            if [ -n "$dep_str" ]; then
                dep_str+=", "
            fi
            dep_str+="$dep"
            dep_name="${dep%%/*}"
            if [[ -n "${extra_dep[$dep_name]-}" ]]; then
                if [ -n "$extra_dep_str" ]; then
                    extra_dep_str+=", "
                fi
                extra_dep_str+="${extra_dep[$dep_name]} (>= ${source_versions[$dep_name]})"
            fi
        done
        curBinNMU="${needs_rebuild_source_binNMU[$key]}"
        curBinNMU=$((curBinNMU + 1))
        if [[ "${#ref_package_versions[@]}" -gt 0 ]]; then
            refVer="${needs_rebuild_source_refver[$key]}"
            refBinNMU="0"
            if [[ -n "$refVer" ]] && [[ "$refVer" = *"+b"+([0-9]) ]]; then
                refBinNMU="${refVer##*"+b"}"
            fi
            if [[ "$refBinNMU" -ge "$curBinNMU" ]]; then
                curBinNMU="$refBinNMU"
            else
                echo "Warning: Increasing binNMU for $src to $curBinNMU to be > reference binNMU in $refVer" >&2
            fi
        fi
        echo "-A ${arch} --binNMU '${curBinNMU}' ${src}_${ver} -m 'Rebuild for outdated Built-Using (${dep_str})'${extra_dep_str:+ --extra-depends='${extra_dep_str}'}"
    fi
done
