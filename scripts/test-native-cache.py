#!/usr/bin/env python3
"""Exercise the cache with a tiny builder and no SDK or network."""
from pathlib import Path
import runpy
import shutil
import tempfile
import unittest


class NativeCacheTest(unittest.TestCase):
    def test_build_inputs_and_outputs(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            scripts = root / "scripts"
            scripts.mkdir()
            source = Path(__file__).with_name("ensure-native.py")
            ensure = runpy.run_path(shutil.copy(source, scripts))["ensure"]
            module = root / "native/libagw"
            upstream = module / "upstream"
            upstream.mkdir(parents=True)
            builder = module / "build.sh"
            builder.write_bytes(b"#!/bin/sh\necho build >> build/count\necho binary > lib.so\n")
            builder.chmod(0o755)
            output = module / "lib.so"

            def build(count, setting="arm64"):
                ensure(module, builder, [output], [setting], False)
                self.assertEqual(len((module / "build/count").read_text().splitlines()), count)

            build(1)
            build(1)
            header = upstream / "gateway.h"
            header.write_text("first")
            build(2)
            header.write_text("other")
            build(3)
            header.unlink()
            build(4)
            (module / "go.sum").write_text("new dependency")
            build(5)
            builder.write_bytes(builder.read_bytes() + b"# flags changed\n")
            build(6)
            output.write_text("damaged")
            with self.assertRaises(SystemExit):
                ensure(module, builder, [output], ["arm64"], True)
            build(7)
            output.unlink()
            build(8)
            build(9, "universal")
            build(9, "universal")


if __name__ == "__main__":
    unittest.main()
