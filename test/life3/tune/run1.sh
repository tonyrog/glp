#!/bin/bash
# run1.sh "name|varp args" instance limit -> name, instance, seconds, result
export LC_ALL=C
c=$1; i=$2; lim=$3
name=${c%%|*}; args=${c#*|}
s=$(date +%s.%N); r=$(eval "timeout $lim varp $args $i.cnf" 2>&1 | tail -1); e=$(date +%s.%N)
printf "%s\t%s\t%.1f\t%s\n" "$name" $i $(echo "$e - $s" | bc) "${r:-timeout}"
