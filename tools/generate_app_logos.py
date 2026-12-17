"""Compatibility entry point for the existing logo generation command."""
from pathlib import Path
import subprocess


if __name__ == "__main__":
    subprocess.run(
        ["dart", "tools/generate_app_logos.dart"],
        cwd=Path(__file__).resolve().parents[1],
        check=True,
    )
