#!/bin/sh
: > "$1"
end=$(($(date +%s) + $3))
while [ -d "$2" ] && [ "$(date +%s)" -lt "$end" ]; do sleep "$4"; done
