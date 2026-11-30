#!/usr/bin/awk -f
# Sums machine-code bytes per function from LLVM assembly, and per
# top-level namespace. Sizes are approximate: on a fixed-width target
# every instruction line is one word, and literal pools are counted by
# their directives; counting stops at each section directive, so the
# read-only data after the code is nobody's.
#
#   awk -f codesize.awk fnlist.txt dv.s
#
# where fnlist.txt holds the names declared `.type NAME,@function`, and
# labels in dv.s read `name:` or `.Lname:` at column 0.
BEGIN { FS = "\t" }

# First input: the function names.
NR == FNR {
    isfn[$1] = 1
    next
}

# A label at column 0 that names a function starts it.
/^[A-Za-z_.$][^:]*:$/ {
    s = $1
    sub(/:$/, "", s)
    sub(/^\.L/, "", s)
    if (s in isfn) cur = s
    next
}

# A section directive ends the function before it: the data the compiler
# emits after the last function — read-only data, the page — is nobody's
# code.
$2 == ".section" {
    cur = ""
    next
}

cur != "" {
    if ($2 ~ /^[A-Za-z]/) { bytes[cur] += 4; next }          # instruction
    if ($2 ~ /^\.asci/) {                                      # string literal
        s = $0
        sub(/^[ \t]*\.ascii[z]?[ \t]*/, "", s)
        bytes[cur] += length(s) + 1
        next
    }
    if ($2 ~ /^\.zero/) { bytes[cur] += $3; next }
    if ($2 ~ /^\.byte/) { bytes[cur] += NF - 2; next }
    if ($2 ~ /^\.(word|long|float)/) { bytes[cur] += 4; next }
    if ($2 ~ /^\.(short|hword)/) { bytes[cur] += 2; next }
    if ($2 ~ /^\.(xword|quad|double)/) { bytes[cur] += 8; next }
}

END {
    for (k in bytes) {
        printf "%d\t%s\n", bytes[k], k
        split(k, p, ".")
        t[p[1]] += bytes[k]
        total += bytes[k]
    }
    for (k in t) printf "%d\tNS %s\n", t[k], k
    printf "%d\tTOTAL\n", total
}
