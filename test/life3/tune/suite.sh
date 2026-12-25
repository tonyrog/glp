#!/bin/sh
# Try varp settings on a suite of 3D Life instances.
#   ./suite.sh configs.txt [limit seconds] [jobs]   -> results.txt (appended)
# configs.txt: one line per setting, "name|varp args" (quote with '...').
# The instances (built from life3cnf.py if missing):
#   s1  box 4, period 2, still      rule 4555
#   s2  box 4, period 4, still      rule 4555
#   s3  box 4, period 4, (1,1,0)    rule 5766
#   s5  box 4, period 2, still      rule 5766
#   s8  box 4, period 6, still      rule 4555
#   g4555 the 4555 glider: box 4, period 4, (-1,0,1)   (hard)
# INST="s1 s3 g4555" ./suite.sh ... picks other instances.
cd "$(dirname "$0")"
cfg=$1; lim=${2:-120}; jobs=${3:-4}
inst=${INST:-"s1 s2 s3 s5 s8"}
mk() { [ -f $1.cnf ] || python3 -I ../life3cnf.py $2 $1.cnf > /dev/null; }
mk s1 "4 2 0 0 0 4 5 5"; mk s2 "4 4 0 0 0 4 5 5"; mk s3 "4 4 1 1 0 5 7 6"
mk s5 "4 2 0 0 0 5 7 6"; mk s8 "4 6 0 0 0 4 5 5"; mk g4555 "4 4 -1 0 1 4 5 5"
while IFS= read -r c; do
    [ -z "$c" ] && continue
    for i in $inst; do printf '%s\0%s\0' "$c" "$i"; done
done < "$cfg" | xargs -0 -n 2 -P "$jobs" sh -c './run1.sh "$0" "$1" '"$lim"' >> results.txt'
sort results.txt
