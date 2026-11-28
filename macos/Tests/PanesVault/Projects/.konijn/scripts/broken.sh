#!/bin/sh
# description: Fails, as a script that goes wrong does
echo "Looking around…"
echo "Something went wrong" >&2
exit 3
