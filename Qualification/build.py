"""Link the disposable service host without starting it or resolving any packages."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shlex
import subprocess

ROOT = Path(__file__).resolve().parents[1]


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def build(directory, output):
    directory, output = directory.absolute(), output.absolute()
    for path in (directory, output):
        if path.resolve() != path or not path.is_relative_to(ROOT / ".build"):
            raise ValueError("Use isolated package scratch under .build")
    objects = directory / "out/Intermediates.noindex/DuskFactory.build/Debug/dusk-service-p.build"
    product = directory / "out/Products/Debug"
    file_list = objects / "Objects-normal" / platform.machine() / "dusk-service.LinkFileList"
    files = [Path(p) for p in shlex.split(file_list.read_text())]
    if files[0].name != "Service.o" or not all(
        p.resolve(strict=True) == p and p.is_relative_to(directory) and p.suffix == ".o" for p in files
    ):
        raise ValueError("Unexpected SwiftPM service link inputs")
    if product / "DuskService.o" not in files:
        raise ValueError("Missing production service objects")
    output.mkdir(mode=0o700)
    host = output / "controlled-service"
    source = ROOT / "Qualification/ServiceHost.swift"
    compiler = subprocess.check_output(["/usr/bin/xcrun", "--find", "swiftc"], text=True).strip()
    module = directory / "checkouts/GRDB.swift/Sources/GRDBSQLite/module.modulemap"
    command = [
        compiler, "-parse-as-library", "-swift-version", "6", "-package-name", ROOT.name.replace("-", "_"),
        "-target", platform.machine() + "-apple-macosx13.0", "-I", str(product),
        "-Xcc", "-fmodule-map-file=" + str(module), str(source),
        *map(str, files[1:]), "-lsqlite3", "-o", str(host),
    ]
    print(shlex.join(command), flush=True)
    subprocess.run(command, check=True, timeout=120)
    inputs = [source, module, file_list, *files[1:], product / "dusk", product / "dusk-service",
              ROOT / "Package.resolved", ROOT / "Package.swift", host, *sorted((ROOT / "Sources").rglob("*.swift"))]
    manifest = {str(p.relative_to(ROOT)): digest(p) for p in inputs}
    with (output / "link.json").open("x") as record:
        json.dump(manifest, record, indent=2, sort_keys=True)
    print("Linked", host, digest(host))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scratch", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    os.umask(0o077)
    build(args.scratch, args.output)
