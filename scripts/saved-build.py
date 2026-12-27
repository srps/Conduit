#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Let SwiftPM reuse a .build saved from another checkout (decision 0068).

    python3 scripts/saved-build.py save       # before saving .build: record each source file's content and time
    python3 scripts/saved-build.py restore    # after restoring it: give the files whose content is the same that time back

SwiftPM compiles a file again when its modification time changes, and a checkout sets every time to now. A file whose
content differs from the recorded one keeps its new time, so it is compiled.
"""
import json
import os
import subprocess
import sys

RECORD = '.build/saved-sources.json'


def blobs():
    """path -> the hash of its content now, for every tracked file."""
    listed = subprocess.run(['git', 'ls-files', '-z'], capture_output=True, text=True, check=True).stdout
    paths = [path for path in listed.split('\0') if path and os.path.isfile(path) and not os.path.islink(path)]
    hashed = subprocess.run(['git', 'hash-object', '--no-filters', '--stdin-paths'], input=''.join(f'{path}\n' for path in paths),
                            capture_output=True, text=True, check=True).stdout.split()
    return dict(zip(paths, hashed, strict=True))


def save():
    with open(RECORD, 'w') as record:
        json.dump({path: [blob, os.stat(path).st_mtime_ns] for path, blob in blobs().items()}, record)


def restore():
    if not os.path.exists(RECORD):
        print('No saved build for this Xcode and these packages, so this job builds from scratch')
        return
    with open(RECORD) as record:
        saved = json.load(record)
    now = blobs()
    same = [path for path, blob in now.items() if path in saved and saved[path][0] == blob]
    for path in same:
        os.utime(path, ns=(saved[path][1], saved[path][1]))
    print(f'Starting from a saved build: {len(same)} of {len(now)} files are as it had them')


if __name__ == '__main__':
    if sys.argv[1:] not in (['save'], ['restore']):
        sys.exit('usage: saved-build.py save|restore')
    save() if sys.argv[1] == 'save' else restore()
