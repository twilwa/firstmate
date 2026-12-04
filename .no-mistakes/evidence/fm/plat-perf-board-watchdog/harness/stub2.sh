#!/usr/bin/env bash
printf '%s\n' "$$" > "$1"
exec sleep 600
