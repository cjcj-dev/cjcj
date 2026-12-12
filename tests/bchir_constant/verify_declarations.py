#!/usr/bin/env python3
"""Observe retained interface declarations in product-emitted final CHIR."""
import argparse
import json
from pathlib import Path
import re

p = argparse.ArgumentParser(description=__doc__)
p.add_argument('root', type=Path)
args = p.parse_args()
directory = args.root / 'ordinary-04_iface_enum'
record = json.loads((directory / 'result.json').read_text())
dumps = list((directory / 'output_CHIR').glob('*_EraseUselessDebugExpr.chirtxt'))
if record['rc'] != 0 or len(dumps) != 1:
    print('ENTRY_FAILURE declarations compiler_rc=', record['rc'], 'dumps=', dumps)
    raise SystemExit(2)
text = dumps[0].read_text()
abstract = re.findall(r'^(?:.*\[abstract\].* Func @_CN7default5Shape4areaHv\(|'
                      r'func @_CN7default5Shape4areaHv: \([^\n]*\) -> Float64$)', text, re.M)
concrete = re.findall(r'^(?:.* Func @_CN7default6Circle4areaHv\(|'
                      r'func @_CN7default6Circle4areaHv: \([^\n]*\) -> Float64 \{$)', text, re.M)
print('TARGET_DECLARATION', json.dumps(dict(abstract=abstract, concrete=concrete,
    passed=len(abstract) == 1 and len(concrete) == 1, path=str(dumps[0]))))
raise SystemExit(0 if len(abstract) == 1 and len(concrete) == 1 else 1)
