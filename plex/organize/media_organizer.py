#!/usr/bin/env python3
"""Move loose media files into per-title folders.

Media servers such as Plex, Jellyfin and Emby match titles more reliably when
every film lives in its own folder::

    Example Film (2001).mkv          Example Film (2001)/
    Example Film (2001).en.srt  -->      Example Film (2001).mkv
    Example Film (2001)-poster.jpg       Example Film (2001).en.srt
                                         Example Film (2001)-poster.jpg

The folder name is parsed from the video filename and follows Plex's movie
naming convention, "Title (Year)". A bare year ("Example Film 2001.mkv") is
also recognised, and names that use underscores or dots instead of spaces are
normalised. Companion files (subtitles, artwork, metadata, and local extras
named with Plex's suffixes such as "-trailer") are grouped with a video when
their name starts with the video's file stem followed by a separator. Longer
stems are matched first, so "Example Film 2 (2004)" never claims the files of
"Example Film (2001)" or the other way round.

The default is a dry run that only prints the plan. Use --apply to move files.
A group is skipped entirely if any destination already exists.
"""

from __future__ import annotations

import argparse
import logging
import re
import shutil
import sys
from dataclasses import dataclass, field
from logging import DEBUG, INFO
from pathlib import Path

LOG = logging.getLogger("media_organizer")

VIDEO_EXTENSIONS = frozenset({".mkv", ".mp4", ".avi", ".m4v", ".mov", ".wmv", ".ts", ".webm"})
COMPANION_EXTENSIONS = frozenset(
    {
        ".srt",
        ".ass",
        ".ssa",
        ".sub",
        ".idx",
        ".smi",
        ".vtt",
        ".nfo",
        ".jpg",
        ".jpeg",
        ".png",
        ".webp",
        ".txt",
        ".xml",
        ".json",
    }
)
# Stem endings that mark a video as a local extra rather than the main title
# (the suffixes from Plex's "local trailers and extras" naming convention).
EXTRA_SUFFIXES = (
    "-behindthescenes",
    "-deleted",
    "-featurette",
    "-interview",
    "-scene",
    "-short",
    "-trailer",
    "-other",
)
COMPANION_SEPARATORS = (".", "-", "_", " ")

# A four-digit year 1900-2099 delimited by start/end or common separators.
_YEAR_RE = re.compile(r"(?<![^\s._\-(\[])((?:19|20)\d{2})(?![^\s._\-)\]])")
_INVALID_FOLDER_CHARS = re.compile(r'[<>:"/\\|?*\x00-\x1f]')


@dataclass(frozen=True)
class TitleInfo:
    """Title and optional year parsed from a filename stem."""

    title: str
    year: int | None = None

    @property
    def folder_name(self) -> str:
        return f"{self.title} ({self.year})" if self.year else self.title


@dataclass(frozen=True)
class Move:
    source: Path
    destination: Path


@dataclass
class Plan:
    moves: list[Move] = field(default_factory=list)
    skipped: list[tuple[Path, str]] = field(default_factory=list)
    unmatched: list[Path] = field(default_factory=list)


def _clean_title(raw: str) -> str:
    text = raw
    # Names without spaces ("Example_Film_2001") use separators for spaces.
    if " " not in text.strip():
        text = text.replace(".", " ").replace("_", " ")
    text = text.strip(" .-_([")
    text = _INVALID_FOLDER_CHARS.sub("", text)
    return re.sub(r"\s+", " ", text).strip()


def parse_title(stem: str) -> TitleInfo:
    """Parse "Title (Year)" from a filename stem.

    The last year-like token that has a non-empty title before it is used, so
    titles that contain or start with a number keep working:
    "1984 (1956)" -> ("1984", 1956). Anything after the year (edition, quality
    notes) is ignored. Without a year the cleaned stem becomes the title.
    """
    for match in reversed(list(_YEAR_RE.finditer(stem))):
        title = _clean_title(stem[: match.start()])
        if title:
            return TitleInfo(title=title, year=int(match.group(1)))
    return TitleInfo(title=_clean_title(stem) or stem)


def is_extra(path: Path) -> bool:
    return path.stem.lower().endswith(EXTRA_SUFFIXES)


def is_primary_video(path: Path) -> bool:
    return path.suffix.lower() in VIDEO_EXTENSIONS and not is_extra(path)


def is_companion_of(candidate: Path, video: Path) -> bool:
    """True if candidate belongs with video by name (and is a known type)."""
    if candidate == video:
        return True
    if candidate.suffix.lower() not in COMPANION_EXTENSIONS | VIDEO_EXTENSIONS:
        return False
    stem = video.stem
    name = candidate.name
    if not name.lower().startswith(stem.lower()):
        return False
    return name[len(stem) :].startswith(COMPANION_SEPARATORS)


def build_plan(library: Path, use_parsed_names: bool = True) -> Plan:
    """Compute the moves for loose files directly inside ``library``.

    Nothing on disk is changed.
    """
    files = sorted(p for p in library.iterdir() if p.is_file() and not p.name.startswith("."))
    videos = sorted(
        (p for p in files if is_primary_video(p)),
        key=lambda p: (-len(p.stem), p.name.lower()),
    )
    plan = Plan()
    assigned: set[Path] = set()

    for video in videos:
        if video in assigned:
            continue
        group = [f for f in files if f not in assigned and is_companion_of(f, video)]
        folder_name = parse_title(video.stem).folder_name if use_parsed_names else video.stem
        folder = library / folder_name

        if folder.exists() and not folder.is_dir():
            plan.skipped.append((video, f"a file named '{folder_name}' already exists"))
            assigned.update(group)
            continue
        clashes = [f.name for f in group if (folder / f.name).exists()]
        if clashes:
            plan.skipped.append((video, f"destination exists: {folder_name}/{clashes[0]}"))
            assigned.update(group)
            continue

        plan.moves.extend(Move(f, folder / f.name) for f in group)
        assigned.update(group)

    plan.unmatched = [f for f in files if f not in assigned]
    return plan


def apply_plan(plan: Plan, dry_run: bool = True) -> int:
    """Execute (or print) the planned moves. Returns the number of moves."""
    count = 0
    for move in plan.moves:
        rel = f"{move.destination.parent.name}/{move.destination.name}"
        if dry_run:
            print(f"WOULD MOVE: {move.source.name} -> {rel}")
        else:
            if move.destination.exists():
                LOG.warning("destination appeared during run, skipping: %s", rel)
                continue
            move.destination.parent.mkdir(exist_ok=True)
            shutil.move(str(move.source), str(move.destination))
            print(f"MOVED: {move.source.name} -> {rel}")
        count += 1
    return count


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Move loose media files into per-title folders (dry run by default).",
    )
    parser.add_argument("library", type=Path, help="folder containing loose media files")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument(
        "--dry-run",
        dest="apply",
        action="store_false",
        help="print the plan without moving anything (default)",
    )
    mode.add_argument("--apply", dest="apply", action="store_true", help="move the files")
    parser.add_argument(
        "--folder-name",
        choices=("parsed", "stem"),
        default="parsed",
        help="'parsed' builds 'Title (Year)' from the filename; 'stem' uses the "
        "video filename without extension unchanged (default: parsed)",
    )
    parser.add_argument("-v", "--verbose", action="store_true", help="debug logging")
    parser.set_defaults(apply=False)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    logging.basicConfig(
        level=DEBUG if args.verbose else INFO,
        format="%(levelname)s: %(message)s",
    )
    library: Path = args.library
    if not library.is_dir():
        LOG.error("directory not found: %s", library)
        return 2

    plan = build_plan(library, use_parsed_names=args.folder_name == "parsed")
    moved = apply_plan(plan, dry_run=not args.apply)

    for path, reason in plan.skipped:
        print(f"SKIPPED: {path.name} ({reason})")
    if plan.unmatched:
        print("\nUnmatched files:")
        for path in plan.unmatched:
            print(f"  {path.name}")
    verb = "moved" if args.apply else "to move"
    skipped, unmatched = len(plan.skipped), len(plan.unmatched)
    print(f"\nSummary: {moved} {verb}, {skipped} groups skipped, {unmatched} unmatched")
    if not args.apply and plan.moves:
        print("Dry run only. Re-run with --apply to move the files.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
