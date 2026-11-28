#!/bin/sh
# description: Says hello and leaves hello.txt in the folder
# A folder's script for the panes scenarios (no execute bit: Konijn runs
# it with its shebang's interpreter). It runs in the folder it was chosen
# for, with the app's `konijn` first on its PATH.
printf 'Hello from %s\n' "$(basename "$KONIJN_FOLDER")" > hello.txt
konijn app notify "Hello from a script" > /dev/null
