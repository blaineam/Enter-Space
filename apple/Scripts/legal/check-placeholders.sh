#!/bin/bash
# Fails while an owner placeholder is left in the Terms or its constants, or while the generated
# files (bundled Terms) differ from their source. Fix: edit Scripts/legal/terms/*.json
# or LegalConstants in EnterSpaceShared/LegalSupport.swift, then run Scripts/legal/build-terms.py.
cd "$(dirname "$0")/../.." || exit 2
rc=0
grep -n '\[COUNTY\]\|\[[A-Z ]*\]' EnterSpaceShared/Legal/EnterSpaceTerms.txt && rc=1
grep -n 'venueCounty = "\[' EnterSpaceShared/LegalSupport.swift && rc=1
python3 Scripts/legal/build-terms.py --check || rc=1
[ $rc -eq 0 ] && echo "no placeholders left" || echo "Resolve the lines above."
exit $rc
