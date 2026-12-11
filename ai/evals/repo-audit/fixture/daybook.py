import argparse
from pathlib import Path


def title(language):
    resource = Path(__file__).with_name("labels") / (language + ".txt")
    return resource.read_text(encoding="utf-8").strip()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("language", choices=("en", "fr"))
    print(title(parser.parse_args().language))
