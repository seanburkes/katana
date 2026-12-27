#!/usr/bin/env bash
# Deterministic checks on build/kernel.elf: header, segments, sections, Limine
# request bytes, symbols, relocations, and map inputs. Does not boot QEMU.
set -uo pipefail
cd "$(dirname "$0")/../.."

elf="${1:-build/kernel.elf}"
start_ms="$(date +%s%3N)"
fail=0
ok()  { printf '  ok    %s\n' "$*"; }
bad() { printf '  FAIL  %s\n' "$*"; fail=1; }
hdr() { printf '\n%s\n' "$*"; }
elapsed_ms() { printf '%d' "$(( $(date +%s%3N) - start_ms ))"; }

if [[ ! -f "$elf" ]]; then
    bad "missing $elf (run just build)"
    exit 1
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

header="$(readelf -hW "$elf" 2>/dev/null || true)"
phdr="$(readelf -lW "$elf" 2>/dev/null || true)"
sections="$(readelf -SW "$elf" 2>/dev/null || true)"

hdr "ELF header"
grep -q 'Class:[[:space:]]*ELF64' <<<"$header" \
    && ok "ELF64" || bad "not ELF64"
grep -qE 'Type:[[:space:]]+EXEC([[:space:]]|$)' <<<"$header" \
    && ok "EXEC (non-PIE)" || bad "not ET_EXEC"
grep -qE 'Machine:[[:space:]]+Advanced Micro Devices X86-64' <<<"$header" \
    && ok "x86-64" || bad "not x86-64"
grep -qE 'Data:[[:space:]]+2.s complement, little endian' <<<"$header" \
    && ok "little-endian" || bad "not little-endian"

entry="$(awk '/Entry point address:/ { print $4 }' <<<"$header")"
if [[ "$entry" =~ ^0x[0-9a-f]+$ ]]; then
    ok "entry point $entry"
else
    bad "could not read entry point"
    entry=0
fi

mapfile -t loads < <(awk '$1 == "LOAD" {
    flags = ""
    for (i = 7; i < NF; i++) flags = flags $i
    print $2, $3, $4, $5, $6, flags, $NF
}' <<<"$phdr")

covered_by_load() { # addr size
    local a="$1" s="$2" line off vaddr paddr filesz memsz flags align
    for line in "${loads[@]}"; do
        read -r off vaddr paddr filesz memsz flags align <<<"$line"
        (( a >= vaddr )) || continue
        if (( a - vaddr + s <= memsz )); then
            return 0
        fi
    done
    return 1
}

hdr "Program headers"
if grep -qE '^[[:space:]]+(INTERP|DYNAMIC|TLS)[[:space:]]' <<<"$phdr"; then
    bad "forbidden program header (INTERP/DYNAMIC/TLS)"
else
    ok "no INTERP/DYNAMIC/TLS program headers"
fi

if (( ${#loads[@]} == 0 )); then
    bad "no PT_LOAD segments"
else
    ok "${#loads[@]} PT_LOAD segments"
fi

entry_in_exec=0
seg_errors=0
for line in "${loads[@]}"; do
    read -r off vaddr paddr filesz memsz flags align <<<"$line"

    if (( align >= 0x1000 )) && (( off % 0x1000 == 0 )) && (( vaddr % 0x1000 == 0 )); then
        :
    else
        bad "segment not page-aligned: $line"
        seg_errors=1
    fi

    if [[ "$flags" == *W* && "$flags" == *E* ]]; then
        bad "writable executable segment: $line"
        seg_errors=1
    fi

    if ! (( vaddr >= 0xffffffff80000000 )); then
        bad "segment below higher-half base: $line"
        seg_errors=1
    fi

    if [[ "$flags" == *E* ]] && (( entry >= vaddr )) && (( entry - vaddr < memsz )); then
        entry_in_exec=1
    fi
done
if (( seg_errors == 0 )); then
    ok "segments page-aligned, higher-half, and never writable+executable"
fi

if (( entry_in_exec )); then
    ok "entry point lies in an executable PT_LOAD"
else
    bad "entry point $entry is not inside an executable PT_LOAD"
fi

hdr "Sections"
sec_line() {
    awk -v want="$1" '
        {
            line = $0
            sub(/^[[:space:]]*\[[[:space:]]*[0-9]+\][[:space:]]+/, "", line)
            n = split(line, f, /[[:space:]]+/)
            if (n >= 2 && f[1] == want) { print line; exit }
        }' <<<"$sections"
}

lr_line="$(sec_line .limine_requests)"
if [[ -z "$lr_line" ]]; then
    bad "missing .limine_requests section"
else
    read -r lr_name lr_type lr_addr lr_off lr_size lr_es lr_flags _ <<<"$lr_line"
    if [[ "$lr_addr" == "ffffffff80000000" ]]; then
        ok ".limine_requests at 0xffffffff80000000"
    else
        bad ".limine_requests address is 0x$lr_addr, expected 0xffffffff80000000"
    fi
    if [[ "$lr_size" =~ ^[0-9a-fA-F]+$ ]] && (( 16#$lr_size > 0 && 16#$lr_size % 8 == 0 )); then
        ok ".limine_requests size 0x$lr_size (8-byte aligned)"
    else
        bad ".limine_requests size is 0x$lr_size, expected a non-zero multiple of 8"
    fi
    if [[ "$lr_flags" == *W* && "$lr_flags" == *A* && "$lr_flags" != *X* ]]; then
        ok ".limine_requests is writable+alloc, not executable"
    else
        bad ".limine_requests flags are '$lr_flags' (expected writable+alloc, not execute)"
    fi
    if covered_by_load "$((16#$lr_addr))" "$((16#$lr_size))"; then
        ok ".limine_requests lies inside a PT_LOAD"
    else
        bad ".limine_requests is not covered by any PT_LOAD"
    fi
fi

text_line="$(sec_line .text)"
if [[ -z "$text_line" ]]; then
    bad "missing .text section"
else
    read -r text_name text_type text_addr text_off text_size text_es text_flags _ <<<"$text_line"
    if [[ "$text_flags" == *A* && "$text_flags" == *X* && "$text_flags" != *W* ]]; then
        ok ".text is alloc+execute, not writable"
    else
        bad ".text flags are '$text_flags' (expected alloc+execute, not writable)"
    fi
    if covered_by_load "$((16#$text_addr))" "$((16#$text_size))"; then
        ok ".text lies inside a PT_LOAD"
    else
        bad ".text is not covered by any PT_LOAD"
    fi
fi

ro_line="$(sec_line .rodata)"
if [[ -z "$ro_line" ]]; then
    bad "missing .rodata section"
else
    read -r ro_name ro_type ro_addr ro_off ro_size ro_es ro_flags _ <<<"$ro_line"
    if [[ "$ro_flags" == *A* && "$ro_flags" != *W* && "$ro_flags" != *X* ]]; then
        ok ".rodata is read-only alloc"
    else
        bad ".rodata flags are '$ro_flags' (expected alloc, not write/execute)"
    fi
    if covered_by_load "$((16#$ro_addr))" "$((16#$ro_size))"; then
        ok ".rodata lies inside a PT_LOAD"
    else
        bad ".rodata is not covered by any PT_LOAD"
    fi
fi

for opt_sec in .data .bss; do
    opt_line="$(sec_line "$opt_sec")"
    [[ -n "$opt_line" ]] || continue
    read -r o_name o_type o_addr o_off o_size o_es o_flags _ <<<"$opt_line"
    [[ "$o_size" == "000000" ]] && continue
    if covered_by_load "$((16#$o_addr))" "$((16#$o_size))"; then
        ok "$opt_sec lies inside a PT_LOAD"
    else
        bad "$opt_sec is not covered by any PT_LOAD"
    fi
done

hdr "Limine requests"
if objcopy --dump-section .limine_requests="$tmp/req.bin" "$elf" 2>/dev/null; then
    mapfile -t req_words < <(od -An -tx8 -v "$tmp/req.bin" | tr -s '[:space:]' '\n' | sed '/^$/d')
    n_words="${#req_words[@]}"
    start_words="f6b8f4b39de7d1ae fab91a6940fcb9cf 785c6ed015d3e316 181e920a7852b9d9"
    base_rev_words="f9562b2d5c95a6c8 6a7b384944536bdc 0000000000000006"
    end_words="adc0e0531bb10d03 9572709f31764c62"
    magic_words="c7b1dd30df4c8b88 0a82e883a194f07b"
    req_ok=1
    req_error=""

    if (( n_words < 9 || (n_words - 9) % 6 != 0 )); then
        req_ok=0
        req_error="wrong length ($n_words words)"
    else
        if [[ "${req_words[*]:0:4}" != "$start_words" ]]; then
            req_ok=0
            req_error="start marker mismatch"
        elif [[ "${req_words[*]:4:3}" != "$base_rev_words" ]]; then
            req_ok=0
            req_error="base revision tag mismatch"
        elif [[ "${req_words[*]:$((n_words - 2)):2}" != "$end_words" ]]; then
            req_ok=0
            req_error="end marker mismatch"
        else
            n_blocks=$(((n_words - 9) / 6))
            for (( b = 0; b < n_blocks; b++ )); do
                off=$((7 + b * 6))
                if [[ "${req_words[*]:$off:2}" != "$magic_words" ]]; then
                    req_ok=0
                    req_error="block $b common magic mismatch"
                    break
                fi
                if [[ "${req_words[off + 4]:-} ${req_words[off + 5]:-}" != "0000000000000000 0000000000000000" ]]; then
                    req_ok=0
                    req_error="block $b revision/response fields are not zero"
                    break
                fi
            done
            if (( req_ok )); then
                ok "start marker, base revision tag (6), $n_blocks request block(s), end marker in order"
            fi
        fi
    fi
    if (( ! req_ok )); then
        bad "Limine request section invalid: $req_error (size=$n_words words, words=${req_words[*]})"
    fi
else
    bad "could not dump .limine_requests"
fi

hdr "Symbols and relocations"
if undef="$(nm -u "$elf" 2>&1)"; then
    if [[ -z "$undef" ]]; then
        ok "no undefined symbols"
    else
        bad "undefined symbols: $(head -n3 <<<"$undef" | tr '\n' ' ')"
    fi
else
    bad "nm -u failed: $undef"
fi

nm_out="$(nm -n "$elf" 2>/dev/null || true)"
sym_addr() { awk -v s="$1" '$3 == s { print $1; exit }' <<<"$nm_out"; }
start_addr="$(sym_addr _start)"
if [[ -n "$start_addr" && "0x$start_addr" == "$entry" ]]; then
    ok "entry symbol _start at $entry"
else
    bad "entry symbol _start (0x${start_addr:-missing}) does not match entry $entry"
fi
for sym in kmain NimMain; do
    if [[ -n "$(sym_addr "$sym")" ]]; then
        ok "symbol $sym present"
    else
        bad "missing symbol $sym"
    fi
done

dyn="$(readelf -dW "$elf" 2>&1 || true)"
if grep -qE 'Dynamic section|\(NEEDED\)' <<<"$dyn"; then
    bad "dynamic section/dependencies present"
else
    ok "no dynamic section or NEEDED entries"
fi

rel="$(readelf -rW "$elf" 2>&1 || true)"
if grep -qE 'Relocation section|R_X86_64_' <<<"$rel"; then
    bad "runtime relocations present"
else
    ok "no runtime relocations"
fi
if grep -qE '\] \.(rel|rela)\.' <<<"$sections"; then
    bad "relocation sections present"
else
    ok "no relocation sections"
fi

if grep -qE '\] \.(tdata|tbss)([[:space:]]|\.)' <<<"$sections"; then
    bad "TLS sections present"
else
    ok "no TLS sections"
fi
if readelf -sW "$elf" 2>/dev/null | awk '$4 == "TLS" { found = 1 } END { exit !found }'; then
    bad "TLS symbols present"
else
    ok "no TLS symbols"
fi

dis="$(objdump -d "$elf" 2>/dev/null || true)"
if grep -qE '%[xyz]mm[0-9]|%mm[0-7]|%st\b' <<<"$dis"; then
    bad "FP/SIMD register operands in disassembly"
else
    ok "no FP/SIMD register operands in disassembly"
fi

hdr "Link map"
if [[ ! -f build/kernel.map ]]; then
    bad "missing build/kernel.map"
else
    if grep -qE '\.a\(|/usr/|libc|libgcc|libclang_rt|libm\.so' build/kernel.map; then
        bad "suspicious archive or host-library input in build/kernel.map"
    else
        ok "no archive or host-library inputs in build/kernel.map"
    fi
    bad_input=0
    map_inputs="$(grep -oE '[^[:space:]]+\.o:' build/kernel.map | sed 's/:$//' | sort -u || true)"
    while IFS= read -r inp; do
        [[ -n "$inp" ]] || continue
        case "$inp" in
            build/*.o|build/nimcache/@*.nim.o) ;;
            *) bad "unexpected link input in map: $inp"; bad_input=1 ;;
        esac
    done <<<"$map_inputs"
    if (( bad_input == 0 )); then
        ok "only build-local kernel objects in build/kernel.map"
    fi
fi

hdr "Summary"
if (( fail == 0 )); then
    printf '  all checks passed in %s ms\n' "$(elapsed_ms)"
else
    printf '  one or more checks failed in %s ms\n' "$(elapsed_ms)"
    exit 1
fi
