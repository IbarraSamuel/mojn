"""Hatchling custom build hook compiling mojson's Mojo CPython extension (`_mojson.so`)."""

import subprocess
import sys
import tempfile
from importlib.metadata import PackageNotFoundError, distribution
from pathlib import Path
from typing import override

from hatchling.builders.config import BuilderConfig
from hatchling.builders.hooks.plugin.interface import BuildHookInterface
from packaging.tags import sys_tags


def _detect_platform_tag() -> str:
    """Detect the target wheel platform tag from Modular wheel metadata or active host."""
    for dist_name in ("mojo-compiler", "mojo", "max-core"):
        try:
            wheel_text = distribution(dist_name).read_text("WHEEL")
        except PackageNotFoundError:
            continue
        if wheel_text is None:
            continue
        platform_tags = {
            line.partition(":")[2].strip().split("-", maxsplit=2)[2]
            for line in wheel_text.splitlines()
            if line.startswith("Tag:")
        }
        if len(platform_tags) == 1 and "any" not in platform_tags:
            return next(iter(platform_tags))

    # Fallback for conda/pixi environments where mojo-compiler is installed as a conda package
    host_tag = next(
        (
            tag.platform
            for tag in sys_tags()
            if tag.interpreter.startswith("cp")
            and tag.abi.startswith("cp")
            and tag.platform != "any"
        ),
        None,
    )
    if host_tag is None:
        msg = "Could not determine platform wheel tag"
        raise RuntimeError(msg)
    return host_tag


class CustomBuildHook(BuildHookInterface[BuilderConfig]):
    @override
    def initialize(self, version: str, build_data: dict[str, object]) -> None:
        if self.target_name == "sdist":
            return

        platform_tag = _detect_platform_tag()

        python_tag = next(
            (
                tag
                for tag in sys_tags()
                if tag.interpreter.startswith("cp") and tag.abi.startswith("cp")
            ),
            None,
        )
        if python_tag is None:
            msg = "Could not determine the active CPython wheel tag"
            raise RuntimeError(msg)

        build_data["tag"] = (
            f"{python_tag.interpreter}-{python_tag.abi}-{platform_tag}"
        )
        build_data["pure_python"] = False

        project_root = Path(self.root)
        src_dir = project_root / "src"
        entry = project_root / "python" / "interop" / "entry.mojo"

        if not src_dir.is_dir():
            msg = f"Mojo source directory not found: {src_dir}"
            raise FileNotFoundError(msg)
        if not entry.is_file():
            msg = f"Mojo Python interop entrypoint not found: {entry}"
            raise FileNotFoundError(msg)

        output = project_root / "python" / "mojson" / "_mojson.so"
        output.parent.mkdir(parents=True, exist_ok=True)

        runtime_rpath = (
            "@loader_path/../modular/lib"
            if sys.platform == "darwin"
            else "$ORIGIN/../modular/lib"
        )

        with tempfile.TemporaryDirectory(prefix="mojson_build_") as tmp:
            tmp_path = Path(tmp)
            mojson_mojoc = tmp_path / "mojson.mojoc"
            subprocess.run(
                ["mojo", "precompile", str(src_dir), "-o", str(mojson_mojoc)],
                cwd=project_root,
                check=True,
            )

            cmd = [
                "mojo",
                "build",
                "-I",
                str(tmp_path),
                "-I",
                str(project_root / "python"),
                str(entry),
                "--emit",
                "shared-lib",
                "-o",
                str(output),
                "-Xlinker",
                "-rpath",
                "-Xlinker",
                runtime_rpath,
            ]
            subprocess.run(cmd, cwd=project_root, check=True)

        force_include = build_data.setdefault("force_include", {})
        if isinstance(force_include, dict):
            force_include[str(output)] = "mojson/_mojson.so"
