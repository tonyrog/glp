#!/bin/sh
# glp on macOS: builds glp and runs maccheck, every step OK / FAIL into
# test/macos/report.txt, pictures csg.png and anim.png next to it.
#
#   ./run.sh            offscreen only (no window, no main thread)
#   ./run.sh window     also glp_view in an epx window for 5 s
#
# epx, scad and cl are looked for next to glp (../epx, ../scad, ../cl)
# or in ERL_LIBS.  Send report.txt (and the pngs) back.
cd "$(dirname "$0")" || exit 1
HERE=$(pwd)
GLP=$(cd ../.. && pwd)
TOP=$(cd "$GLP/.." && pwd)
REPORT="$HERE/report.txt"

{
    echo "glp macOS check  $(date)"
    echo
    echo "== machine =="
    sw_vers 2>/dev/null
    uname -m
    sysctl -n machdep.cpu.brand_string 2>/dev/null
    echo
    echo "== git =="
    for d in "$GLP" "$TOP/epx" "$TOP/scad" "$TOP/cl"; do
        [ -d "$d/.git" ] && echo "$(basename "$d"): $(git -C "$d" log -1 --format='%h %s')"
    done
    echo
    echo "== erts main thread API (ERL_NIF_MAIN_THREAD_API) =="
    ROOT=$(erl -noshell -eval 'io:format("~s",[code:root_dir()]),halt().')
    grep -l "ERL_NIF_MAIN_THREAD_API" "$ROOT"/erts-*/include/erl_nif.h "$ROOT"/usr/include/erl_nif.h 2>/dev/null || echo "not in this erts"
    echo
    echo "== build glp =="
} > "$REPORT"

( cd "$GLP" && make 2>&1 ) | tail -15 >> "$REPORT"
ls -l "$GLP"/priv/*.so >> "$REPORT" 2>&1
erlc -o "$HERE" "$HERE/maccheck.erl" >> "$REPORT" 2>&1 || { cat "$REPORT"; exit 1; }

PA="-pa $GLP/ebin -pa $HERE"
for d in epx scad cl; do [ -d "$TOP/$d/ebin" ] && PA="$PA -pa $TOP/$d/ebin"; done

erl -noshell $PA -run maccheck run "$HERE" "${1:-offscreen}" 2>&1 | grep -v "^ECHO"
echo
echo "report: $REPORT"
