#!/bin/bash
# Print the entries of one of the list files, one per line:   list.sh FILE
#
# `#` starts a comment, the space around an entry is dropped, and so are empty lines. A file that
# is not there has no entries.
[ -f "$1" ] || exit 0
tr -d '\r' < "$1" | sed -e 's/#.*$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e '/^$/d'
