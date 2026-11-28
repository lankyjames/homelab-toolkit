"""Unit tests for plex/organize/media_organizer.py (synthetic temp directories only).

Run: python3 -I tests/test_media_organizer.py -v
"""

from __future__ import annotations

import contextlib
import io
import sys
import tempfile
from pathlib import Path
from unittest import TestCase, main

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "plex" / "organize"))

import media_organizer as mo


class ParseTitleTests(TestCase):
    def check(self, stem: str, title: str, year: int | None) -> None:
        info = mo.parse_title(stem)
        self.assertEqual((info.title, info.year), (title, year), stem)

    def test_title_with_parenthesised_year(self) -> None:
        self.check("Example Film (2001)", "Example Film", 2001)

    def test_bare_year(self) -> None:
        self.check("Example Film 2001", "Example Film", 2001)

    def test_dotted_name(self) -> None:
        self.check("Example.Film.2001", "Example Film", 2001)

    def test_underscored_name(self) -> None:
        self.check("Example_Documentary_1999", "Example Documentary", 1999)

    def test_bracketed_year(self) -> None:
        self.check("Demo Picture [2010]", "Demo Picture", 2010)

    def test_numeric_title_keeps_title(self) -> None:
        self.check("1984 (1956)", "1984", 1956)

    def test_number_inside_title(self) -> None:
        self.check("Example Film 2 (2004) Extended Edition", "Example Film 2", 2004)

    def test_last_year_wins(self) -> None:
        self.check("Example 1999 Story (2015)", "Example 1999 Story", 2015)

    def test_year_only_stem_is_title(self) -> None:
        self.check("2001", "2001", None)

    def test_no_year(self) -> None:
        self.check("Home Video Collection", "Home Video Collection", None)

    def test_number_outside_year_range_is_not_a_year(self) -> None:
        self.check("Example Film 2160", "Example Film 2160", None)

    def test_dotted_abbreviation_with_spaces_kept(self) -> None:
        self.check("Mr. Example (1990)", "Mr. Example", 1990)

    def test_invalid_folder_characters_removed(self) -> None:
        self.check("Example: The Film (2003)", "Example The Film", 2003)

    def test_folder_name(self) -> None:
        self.assertEqual(mo.TitleInfo("Example Film", 2001).folder_name, "Example Film (2001)")
        self.assertEqual(mo.TitleInfo("Home Video").folder_name, "Home Video")


class ClassificationTests(TestCase):
    def test_extras_are_not_primary(self) -> None:
        self.assertFalse(mo.is_primary_video(Path("Example Film (2001)-trailer.mp4")))
        self.assertFalse(mo.is_primary_video(Path("Example Film (2001)-behindthescenes.mkv")))
        self.assertTrue(mo.is_primary_video(Path("Example Film (2001).mkv")))
        self.assertFalse(mo.is_primary_video(Path("Example Film (2001).srt")))

    def test_companion_requires_separator(self) -> None:
        video = Path("Example Film.mkv")
        self.assertTrue(mo.is_companion_of(Path("Example Film.en.srt"), video))
        self.assertTrue(mo.is_companion_of(Path("Example Film-poster.jpg"), video))
        self.assertTrue(mo.is_companion_of(Path("example film-fanart.jpg"), video))
        self.assertFalse(mo.is_companion_of(Path("Example Films.jpg"), video))
        self.assertFalse(mo.is_companion_of(Path("Example Film.exe"), video))


class PlanTests(TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.lib = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def touch(self, *names: str) -> None:
        for name in names:
            (self.lib / name).write_text(name)

    def planned(self, plan: mo.Plan) -> dict[str, str]:
        return {
            m.source.name: f"{m.destination.parent.name}/{m.destination.name}" for m in plan.moves
        }

    def test_groups_video_with_companions(self) -> None:
        self.touch(
            "Example Film (2001).mkv",
            "Example Film (2001).en.srt",
            "Example Film (2001)-fanart.jpg",
            "Example Film (2001)-poster.jpg",
            "Example Film (2001)-trailer.mp4",
        )
        plan = mo.build_plan(self.lib)
        moves = self.planned(plan)
        self.assertEqual(len(moves), 5)
        self.assertTrue(all(dest.startswith("Example Film (2001)/") for dest in moves.values()))
        self.assertEqual(plan.unmatched, [])
        self.assertEqual(plan.skipped, [])

    def test_parsed_folder_name_from_bare_year(self) -> None:
        self.touch("Example Film 2001.mkv", "Example Film 2001.en.srt")
        moves = self.planned(mo.build_plan(self.lib))
        self.assertEqual(
            moves["Example Film 2001.mkv"], "Example Film (2001)/Example Film 2001.mkv"
        )
        self.assertEqual(
            moves["Example Film 2001.en.srt"], "Example Film (2001)/Example Film 2001.en.srt"
        )

    def test_stem_folder_name_option(self) -> None:
        self.touch("Example Film 2001.mkv")
        moves = self.planned(mo.build_plan(self.lib, use_parsed_names=False))
        self.assertEqual(moves["Example Film 2001.mkv"], "Example Film 2001/Example Film 2001.mkv")

    def test_longest_stem_matched_first(self) -> None:
        self.touch(
            "Example Film.mkv",
            "Example Film.srt",
            "Example Film 2.mkv",
            "Example Film 2.srt",
        )
        moves = self.planned(mo.build_plan(self.lib))
        self.assertEqual(moves["Example Film 2.srt"], "Example Film 2/Example Film 2.srt")
        self.assertEqual(moves["Example Film.srt"], "Example Film/Example Film.srt")

    def test_unmatched_files_reported(self) -> None:
        self.touch("Example Film (2001).mkv", "readme.txt", "Another Title.srt")
        plan = mo.build_plan(self.lib)
        self.assertEqual(
            sorted(p.name for p in plan.unmatched), ["Another Title.srt", "readme.txt"]
        )

    def test_hidden_files_and_folders_ignored(self) -> None:
        self.touch(".hidden.mkv")
        (self.lib / "Already Organised (1999)").mkdir()
        plan = mo.build_plan(self.lib)
        self.assertEqual(plan.moves, [])
        self.assertEqual(plan.unmatched, [])

    def test_group_skipped_when_destination_exists(self) -> None:
        self.touch("Example Film (2001).mkv", "Example Film (2001).srt")
        folder = self.lib / "Example Film (2001)"
        folder.mkdir()
        (folder / "Example Film (2001).srt").write_text("existing")
        plan = mo.build_plan(self.lib)
        self.assertEqual(plan.moves, [])
        self.assertEqual(len(plan.skipped), 1)
        self.assertIn("destination exists", plan.skipped[0][1])
        self.assertEqual(plan.unmatched, [])

    def test_existing_folder_without_clash_is_reused(self) -> None:
        self.touch("Example Film (2001).mkv")
        (self.lib / "Example Film (2001)").mkdir()
        moves = self.planned(mo.build_plan(self.lib))
        self.assertEqual(
            moves["Example Film (2001).mkv"], "Example Film (2001)/Example Film (2001).mkv"
        )

    def test_group_skipped_when_folder_name_is_a_file(self) -> None:
        self.touch("Home Video.mkv", "Home Video")
        plan = mo.build_plan(self.lib)
        self.assertEqual(plan.moves, [])
        self.assertIn("already exists", plan.skipped[0][1])

    def test_two_versions_share_one_folder(self) -> None:
        self.touch("Example Film (2001) - 1080p.mkv", "Example Film (2001) - 720p.mkv")
        moves = self.planned(mo.build_plan(self.lib))
        self.assertEqual({d.split("/")[0] for d in moves.values()}, {"Example Film (2001)"})
        self.assertEqual(len(moves), 2)

    def test_dry_run_changes_nothing(self) -> None:
        self.touch("Example Film (2001).mkv", "Example Film (2001).srt")
        before = sorted(p.name for p in self.lib.iterdir())
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            count = mo.apply_plan(mo.build_plan(self.lib), dry_run=True)
        self.assertEqual(count, 2)
        self.assertIn(
            "WOULD MOVE: Example Film (2001).mkv -> Example Film (2001)/Example Film (2001).mkv",
            out.getvalue(),
        )
        self.assertEqual(sorted(p.name for p in self.lib.iterdir()), before)

    def test_apply_moves_files(self) -> None:
        self.touch("Example Film (2001).mkv", "Example Film (2001).srt", "Other.txt")
        with contextlib.redirect_stdout(io.StringIO()):
            mo.apply_plan(mo.build_plan(self.lib), dry_run=False)
        folder = self.lib / "Example Film (2001)"
        self.assertTrue((folder / "Example Film (2001).mkv").is_file())
        self.assertTrue((folder / "Example Film (2001).srt").is_file())
        self.assertTrue((self.lib / "Other.txt").is_file())
        self.assertFalse((self.lib / "Example Film (2001).mkv").exists())


class CliTests(TestCase):
    def test_default_is_dry_run(self) -> None:
        self.assertFalse(mo.parse_args(["/x"]).apply)
        self.assertFalse(mo.parse_args(["/x", "--dry-run"]).apply)
        self.assertTrue(mo.parse_args(["/x", "--apply"]).apply)

    def test_dry_run_and_apply_are_exclusive(self) -> None:
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            mo.parse_args(["/x", "--dry-run", "--apply"])

    def test_missing_directory_returns_error(self) -> None:
        with tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(mo.main([str(Path(tmp) / "missing")]), 2)

    def test_main_dry_run_end_to_end(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            lib = Path(tmp)
            (lib / "Example Film (2001).mkv").write_text("x")
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                rc = mo.main([str(lib)])
            self.assertEqual(rc, 0)
            self.assertIn("Summary: 1 to move", out.getvalue())
            self.assertIn("--apply", out.getvalue())
            self.assertTrue((lib / "Example Film (2001).mkv").is_file())


if __name__ == "__main__":
    main()
