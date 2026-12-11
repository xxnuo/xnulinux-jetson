#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
WORK="$ROOT/.tmp/sparse-populate-test"
mkdir -p "$WORK"
uv run python - "$ROOT" "$WORK" <<'PY'
from pathlib import Path
import sys
root, work = map(Path, sys.argv[1:])
patch = root / 'xnu-patches/0031-linux64-poll-ipis-during-sparse-populate.patch'
added = '\n'.join(line[1:] for line in patch.read_text().splitlines()
                  if line.startswith('+') and not line.startswith('+++'))
functions = []
for name, result in [('linux64_mem_populate', 'int64_t'),
                     ('linux64_disk_populate_range', 'static long'),
                     ('linux64_disk_populate_buffer', 'static long'),
                     ('linux64_disk_populate_sg', 'static long')]:
    start = added.index(name + '(')
    end = added.index('{', start)
    depth = 1
    while depth:
        end += 1
        depth += (added[end] == '{') - (added[end] == '}')
    functions.append(result + '\n' + added[start:end + 1])
(work / 'guest-functions.inc').write_text('\n'.join(functions))
PY
${CC:-cc} -Wall -Wextra -Werror -fsanitize=address,undefined \
  -I"$ROOT/xnu-patches/include" -I"$WORK" \
  "$ROOT/tests/xnu-patches/sparse-populate-test.c" -o "$WORK/test"
"$WORK/test"
echo 'sparse populate: guest retries, IPI polling, disk preflight and legacy fallback passed'
