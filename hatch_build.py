"""Hatchling custom build hook compiling mojn's Mojo CPython extension (`_mojn.so`)."""

import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
from importlib.metadata import PackageNotFoundError, distribution
from pathlib import Path
from typing import override

from hatchling.builders.config import BuilderConfig
from hatchling.builders.hooks.plugin.interface import BuildHookInterface
from packaging.tags import sys_tags

_MACOSX_TAG_RE = re.compile(r"^macosx_(\d+)_(\d+)_")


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


def _resolve_target_flags(version: str) -> list[str]:
    """Return portable `--target-cpu` / `--target-features` flags for wheel builds.

    Editable builds target the host CPU by default unless overridden via
    `MOJN_TARGET_CPU` / `MOJN_TARGET_FEATURES`. Standard wheel builds default
    to portable baselines so CI wheels do not SIGILL on older CPUs.
    Set `MOJN_TARGET_CPU=native` to opt out and target the host CPU.
    """
    env_cpu = os.environ.get("MOJN_TARGET_CPU", "").strip()
    env_features = os.environ.get("MOJN_TARGET_FEATURES", "").strip()

    if env_cpu.lower() == "native":
        return []
    if env_cpu:
        flags = ["--target-cpu", env_cpu]
        if env_features:
            flags.extend(["--target-features", env_features])
        return flags
    if env_features:
        return ["--target-features", env_features]

    if version == "editable":
        return []

    arch = platform.machine().lower()
    if sys.platform == "darwin" and arch in ("arm64", "aarch64"):
        return ["--target-cpu", "apple-m1"]
    if sys.platform.startswith("linux") and arch in ("x86_64", "amd64"):
        return ["--target-cpu", "x86-64-v3", "--target-features", "+pclmul"]
    if sys.platform.startswith("linux") and arch in ("aarch64", "arm64"):
        return ["--target-cpu", "generic", "--target-features", "+neon,+aes"]
    return []


def _resolve_mojo_executable() -> str:
    """Prefer the `mojo` binary installed alongside the active Python interpreter."""
    env_mojo = Path(sys.executable).parent / "mojo"
    if env_mojo.is_file() and os.access(env_mojo, os.X_OK):
        return str(env_mojo)
    found = shutil.which("mojo")
    return found if found is not None else "mojo"


def _build_env(platform_tag: str) -> dict[str, str]:
    """Prepare subprocess environment for `mojo build`."""
    env = os.environ.copy()
    if sys.platform == "darwin" and "MACOSX_DEPLOYMENT_TARGET" not in env:
        match = _MACOSX_TAG_RE.match(platform_tag)
        if match is not None:
            env["MACOSX_DEPLOYMENT_TARGET"] = f"{match.group(1)}.{match.group(2)}"
    return env


def _sanitize_rpaths(output: Path, runtime_rpath: str) -> None:
    """Remove absolute build-host RPATHs embedded by `mojo build` so wheels are portable."""
    if sys.platform == "darwin":
        otool = shutil.which("otool")
        install_name_tool = shutil.which("install_name_tool")
        if otool is None or install_name_tool is None:
            return
        proc = subprocess.run(
            [otool, "-l", str(output)],
            capture_output=True,
            text=True,
            check=True,
        )
        lines = proc.stdout.splitlines()
        rpaths_to_delete: list[str] = []
        for idx, line in enumerate(lines):
            if "cmd LC_RPATH" in line:
                for sub in lines[idx + 1 : idx + 5]:
                    stripped = sub.strip()
                    if stripped.startswith("path "):
                        rpath = stripped.removeprefix("path ").split(
                            " (offset", maxsplit=1
                        )[0]
                        if rpath != runtime_rpath:
                            rpaths_to_delete.append(rpath)
                        break
        for rpath in rpaths_to_delete:
            subprocess.run(
                [install_name_tool, "-delete_rpath", rpath, str(output)],
                check=True,
            )
    elif sys.platform.startswith("linux"):
        patchelf = shutil.which("patchelf")
        if patchelf is not None:
            subprocess.run(
                [patchelf, "--set-rpath", runtime_rpath, str(output)],
                check=True,
            )


class CustomBuildHook(BuildHookInterface[BuilderConfig]):
    _build_tmp_dir: tempfile.TemporaryDirectory[str] | None = None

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
        src_dir = project_root / "src" / "mojn"
        entry = project_root / "python" / "interop" / "entry.mojo"

        if not src_dir.is_dir():
            msg = f"Mojo source directory not found: {src_dir}"
            raise FileNotFoundError(msg)
        if not entry.is_file():
            msg = f"Mojo Python interop entrypoint not found: {entry}"
            raise FileNotFoundError(msg)

        if version == "editable":
            output = project_root / "python" / "mojn" / "_mojn.so"
            output.parent.mkdir(parents=True, exist_ok=True)
        else:
            self._build_tmp_dir = tempfile.TemporaryDirectory(
                prefix="mojn_wheel_"
            )
            output = Path(self._build_tmp_dir.name) / "_mojn.so"

        runtime_rpath = (
            "@loader_path/../modular/lib"
            if sys.platform == "darwin"
            else "$ORIGIN/../modular/lib"
        )
        target_flags = _resolve_target_flags(version)
        env = _build_env(platform_tag)

        mojo_exe = _resolve_mojo_executable()
        with tempfile.TemporaryDirectory(prefix="mojn_precompile_") as tmp:
            tmp_path = Path(tmp)
            mojn_mojoc = tmp_path / "mojn.mojoc"
            subprocess.run(
                [
                    mojo_exe,
                    "precompile",
                    "--Werror",
                    str(src_dir),
                    "-o",
                    str(mojn_mojoc),
                ],
                cwd=project_root,
                env=env,
                check=True,
            )

            cmd = [
                mojo_exe,
                "build",
                "--optimization-level",
                "3",
                *target_flags,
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
            if sys.platform == "darwin":
                cmd.extend(
                    ["-Xlinker", "-install_name", "-Xlinker", "@rpath/_mojn.so"]
                )
            subprocess.run(cmd, cwd=project_root, env=env, check=True)

        if version != "editable":
            _sanitize_rpaths(output, runtime_rpath)

        force_include = build_data.setdefault("force_include", {})
        if isinstance(force_include, dict):
            force_include[str(output)] = "mojn/_mojn.so"

    @override
    def finalize(
        self, version: str, build_data: dict[str, object], artifact_path: str
    ) -> None:
        if self._build_tmp_dir is not None:
            self._build_tmp_dir.cleanup()
            self._build_tmp_dir = None
