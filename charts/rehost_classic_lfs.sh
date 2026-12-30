#!/usr/bin/env bash
# rehost_classic_lfs.sh — RETIRED. It changes nothing.
#
# It used to undo uploads that had landed on Xet storage, which the app cannot read. To do that it deleted each
# live chart pack before uploading its replacement, and re-published index.json whatever had failed, so one dropped
# connection left a chart missing for every pilot. publish_packs.py now turns Xet off, checks every pack with the
# app's own kind of request, and leaves the live index alone if anything fails.
echo "rehost_classic_lfs.sh is retired and does nothing. Use publish_packs.py:" >&2
echo "  CYCLE=<MM-DD-YYYY> OUT=<packs dir> ~/chartenv/bin/python3 charts/publish_packs.py --publish" >&2
exit 1
