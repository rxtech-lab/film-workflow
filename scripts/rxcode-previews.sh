#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
for style in Technical Editorial 'Product walkthrough'; do
  python3 - "$1" "$style" <<'PY'
import json,sys,pathlib
folder,style=pathlib.Path(sys.argv[1]),sys.argv[2]
data=json.loads(pathlib.Path('RxCodeExtension/Fixture/scenes.json').read_text())
data['scenes']=data['scenes'][:1]
data.update(style=style,frames=[150])
s=data['scenes'][0]
if style=='Editorial':
 s.update(kind='comparison',title='From plan to pitch',labels=['Before','After'],narration='Show the difference.')
elif style=='Product walkthrough':
 s.update(kind='journey',title='Export the walkthrough',labels=['Choose','Review','Save MP4'],narration='Follow each step.')
else: s.update(title='The request path',narration='Credentials stay inside RxCode.')
(folder/'index.tsx').write_text(pathlib.Path('RxCodeExtension/Resources/PlanVideoTemplates/index.tsx').read_text().replace('/*PLAN_DATA*/',json.dumps(data)))
PY
  "${MOTIONSWIFT_ROOT:-../MotionSwift}/.build/release/motionswift" still --compiler=portable --project "$1" --entry index.tsx PlanVideo "$1/$style.png" --frame=113
  sips -Z 720 "$1/$style.png" --out "RxCodeExtension/Resources/StylePreviews/$style.png"
done
