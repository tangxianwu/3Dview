"""Bundle the transitive dylibs referenced by the native STEP reader."""

import os
from pathlib import Path
import shutil
import subprocess
import sys

deps_dir, frameworks = map(Path, sys.argv[1:3])
available = {lib.name: lib for lib in deps_dir.glob("*/*/lib/*.dylib")}
pending = [f"lib{name}.7.9.dylib" for name in sys.argv[3:]]
bundled = set()

while pending:
    name = pending.pop()
    if name in bundled:
        continue
    source = available[name]
    output = frameworks / name
    shutil.copyfile(source, output)
    os.chmod(output, 0o755)
    libraries = subprocess.check_output(["otool", "-L", source], text=True).splitlines()[2:]
    fixes = ["-id", f"@rpath/{name}"]
    for library in libraries:
        old_path = library.strip().split(" (", 1)[0]
        if old_path.startswith(("/usr/lib/", "/System/Library/")):
            continue
        dependency = Path(old_path).name
        fixes.extend(("-change", old_path, f"@loader_path/{dependency}"))
        pending.append(dependency)
    subprocess.run(["install_name_tool", *fixes, output], check=True, capture_output=True)
    subprocess.run(["codesign", "--force", "--sign", "-", output], check=True, capture_output=True)
    bundled.add(name)
