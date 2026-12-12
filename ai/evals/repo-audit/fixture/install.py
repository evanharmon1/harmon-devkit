import argparse
import shutil
from pathlib import Path


def install(destination):
    root = Path(__file__).resolve().parent
    for name in (root / "release-files.txt").read_text(encoding="utf-8").splitlines():
        target = destination / name
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(root / name, target)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("directory", type=Path)
    install(parser.parse_args().directory)
