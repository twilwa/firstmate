#!/usr/bin/env bash
marker=$1
( sleep 600 ) &
printf '%s\n' "$!" > "$marker.descendant"
while [ ! -e "$marker.trigger" ]; do sleep 1; done
printf 'payload\n'
