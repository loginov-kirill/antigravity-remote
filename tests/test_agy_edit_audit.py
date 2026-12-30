from __future__ import annotations

import datetime as dt
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))

import agy_edit_audit as audit  # noqa: E402

UTC = dt.timezone.utc


def at(hour: int, minute: int = 0, second: int = 0) -> dt.datetime:
    return dt.datetime(2026, 12, 30, hour, minute, second, tzinfo=UTC)


def event(
    family: str,
    session: str,
    when: dt.datetime,
    path: str,
    new: str | None = None,
    old: str | None = None,
    kind: str = audit.KIND_REPLACE,
    tool: str = "Bash",
) -> audit.EditEvent:
    return audit.EditEvent(
        family=family,
        session=session,
        label="",
        when=when,
        path=path,
        kind=kind,
        tool=tool,
        old=old,
        new=new,
    )


class HeredocParsingTests(unittest.TestCase):
    def test_iter_heredocs_skips_bodies_so_nested_markers_are_not_doubled(self) -> None:
        command = (
            "python3 - <<'PY'\n"
            "print('inner <<\\'PY\\' marker')\n"
            "PY\n"
            "cat > notes.md <<'MD'\n"
            "hello\n"
            "MD\n"
        )
        docs = list(audit.iter_heredocs(command))
        self.assertEqual(len(docs), 2)
        self.assertEqual(docs[0].word, "PY")
        self.assertIn("inner", docs[0].body)
        self.assertEqual(docs[1].word, "MD")
        self.assertEqual(docs[1].body, "hello\n")

    def test_cat_heredoc_is_a_whole_file_write(self) -> None:
        command = "cat > docs/NOTES.md <<'MD'\n# Title\n\nbody line\nMD\n"
        edits = audit.extract_bash_edits(command)
        self.assertEqual(len(edits), 1)
        self.assertEqual(edits[0].path, "docs/NOTES.md")
        self.assertEqual(edits[0].kind, audit.KIND_WRITE)
        self.assertIn("body line", edits[0].new or "")

    def test_append_heredoc_is_reported_as_an_append(self) -> None:
        command = "cat >> MEMORY.md <<'EOF'\n- one more lesson learned\nEOF\n"
        edits = audit.extract_bash_edits(command)
        self.assertEqual([e.kind for e in edits], [audit.KIND_APPEND])

    def test_effective_cwd_follows_a_leading_cd(self) -> None:
        command = "cd /tmp/elsewhere && python3 - <<'PY'\nprint(1)\nPY"
        self.assertEqual(audit.effective_cwd(command, "/repo"), "/tmp/elsewhere")
        self.assertEqual(audit.effective_cwd("python3 x.py", "/repo"), "/repo")

    def test_effective_cwd_ignores_a_cd_inside_the_heredoc_body(self) -> None:
        command = "python3 - <<'PY'\nimport os\n# cd /not/this/one\nPY"
        self.assertEqual(audit.effective_cwd(command, "/repo"), "/repo")


class PythonEditExtractionTests(unittest.TestCase):
    def test_pathlib_read_replace_write_round_trip(self) -> None:
        code = (
            "import pathlib\n"
            "p = pathlib.Path('Makefile')\n"
            "s = p.read_text()\n"
            "s = s.replace('old target', 'new target')\n"
            "p.write_text(s)\n"
        )
        edits = audit.parse_python_edits(code)
        self.assertEqual(len(edits), 1)
        self.assertEqual(edits[0].path, "Makefile")
        self.assertEqual(edits[0].old, "old target")
        self.assertEqual(edits[0].new, "new target")
        self.assertEqual(edits[0].kind, audit.KIND_REPLACE)

    def test_open_write_with_named_fragments(self) -> None:
        code = (
            "p='src/App.swift'\n"
            "s=open(p,encoding='utf-8').read()\n"
            "old='''let a = 1\nlet b = 2\n'''\n"
            "new='''let a = 3\nlet b = 4\n'''\n"
            "assert old in s\n"
            "open(p,'w',encoding='utf-8').write(s.replace(old,new))\n"
        )
        edits = audit.parse_python_edits(code)
        self.assertEqual([e.path for e in edits], ["src/App.swift"])
        self.assertEqual(edits[0].old, "let a = 1\nlet b = 2\n")
        self.assertEqual(edits[0].new, "let a = 3\nlet b = 4\n")

    def test_several_replaces_on_one_file_are_all_recovered(self) -> None:
        code = (
            "import pathlib\n"
            "p = pathlib.Path('Makefile')\n"
            "s = p.read_text()\n"
            "s = s.replace('a one', 'a two')\n"
            "s = s.replace('b one', 'b two')\n"
            "p.write_text(s)\n"
        )
        edits = audit.parse_python_edits(code)
        self.assertEqual(len(edits), 2)
        self.assertEqual({e.new for e in edits}, {"a two", "b two"})

    def test_read_only_script_reports_nothing(self) -> None:
        code = (
            "import json\n"
            "for line in open('transcript.jsonl'):\n"
            "    print(line.replace('a', 'b'))\n"
        )
        self.assertEqual(audit.parse_python_edits(code), [])

    def test_whole_file_write_keeps_the_new_contents(self) -> None:
        code = "import pathlib\npathlib.Path('a.txt').write_text('fresh body here')\n"
        edits = audit.parse_python_edits(code)
        self.assertEqual(len(edits), 1)
        self.assertEqual(edits[0].kind, audit.KIND_WRITE)
        self.assertEqual(edits[0].new, "fresh body here")

    def test_with_open_handle_is_followed(self) -> None:
        code = (
            "p = 'conf.json'\n"
            "with open(p, 'w') as fh:\n"
            "    fh.write('{\"k\": 1}')\n"
        )
        edits = audit.parse_python_edits(code)
        self.assertEqual([(e.path, e.kind) for e in edits], [("conf.json", audit.KIND_WRITE)])

    def test_broken_python_does_not_raise(self) -> None:
        self.assertEqual(audit.parse_python_edits("def (:\n"), [])

    def test_python_dash_c_is_parsed_too(self) -> None:
        command = (
            "python3 -c 'import pathlib; "
            "pathlib.Path(\"x.txt\").write_text(\"written inline\")'"
        )
        edits = audit.extract_bash_edits(command)
        self.assertEqual([e.new for e in edits], ["written inline"])


class ToolUseExtractionTests(unittest.TestCase):
    def test_edit_and_write_tool_calls(self) -> None:
        edit_block = {
            "type": "tool_use",
            "name": "Edit",
            "input": {"file_path": "/repo/a.py", "old_string": "x", "new_string": "y"},
        }
        write_block = {
            "type": "tool_use",
            "name": "Write",
            "input": {"file_path": "/repo/b.py", "content": "body"},
        }
        self.assertEqual(
            audit._edits_from_tool_use(edit_block),
            [audit.ParsedEdit(path="/repo/a.py", kind=audit.KIND_REPLACE, old="x", new="y")],
        )
        self.assertEqual(
            audit._edits_from_tool_use(write_block),
            [audit.ParsedEdit(path="/repo/b.py", kind=audit.KIND_WRITE, new="body")],
        )

    def test_scan_claude_reads_heredoc_edits_from_a_synthetic_transcript(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            projects = Path(tmp) / "projects"
            (projects / "sess" / "subagents").mkdir(parents=True)
            command = (
                "python3 - <<'PY'\n"
                "import pathlib\n"
                "p = pathlib.Path('Makefile')\n"
                "s = p.read_text()\n"
                "s = s.replace('before', 'after')\n"
                "p.write_text(s)\n"
                "PY\n"
            )
            rows = [
                {"type": "ai-title", "aiTitle": "Repo cleanup"},
                {
                    "type": "assistant",
                    "timestamp": "2026-12-30T05:00:00.000Z",
                    "cwd": "/repo",
                    "message": {
                        "role": "assistant",
                        "content": [
                            {
                                "type": "tool_use",
                                "name": "Bash",
                                "input": {"command": command},
                            }
                        ],
                    },
                },
                {
                    "type": "assistant",
                    "timestamp": "2026-12-30T06:00:00.000Z",
                    "cwd": "/repo",
                    "message": {
                        "role": "assistant",
                        "content": [
                            {
                                "type": "tool_use",
                                "name": "Bash",
                                "input": {"command": "git add -A && git commit -m x"},
                            }
                        ],
                    },
                },
                {
                    "type": "assistant",
                    "timestamp": "2026-12-31T06:00:00.000Z",
                    "cwd": "/repo",
                    "message": {
                        "role": "assistant",
                        "content": [
                            {
                                "type": "tool_use",
                                "name": "Write",
                                "input": {"file_path": "/repo/late.py", "content": "late"},
                            }
                        ],
                    },
                },
            ]
            transcript = projects / "sess.jsonl"
            transcript.write_text(
                "\n".join(json.dumps(row) for row in rows) + "\n", encoding="utf-8"
            )
            sub = projects / "sess" / "subagents" / "agent-aa.jsonl"
            sub.write_text(
                json.dumps(
                    {
                        "type": "assistant",
                        "timestamp": "2026-12-30T05:30:00.000Z",
                        "cwd": "/repo",
                        "message": {
                            "role": "assistant",
                            "content": [
                                {
                                    "type": "tool_use",
                                    "name": "Edit",
                                    "input": {
                                        "file_path": "notes.md",
                                        "old_string": "one",
                                        "new_string": "two",
                                    },
                                }
                            ],
                        },
                    }
                )
                + "\n",
                encoding="utf-8",
            )

            events, commands, labels = audit.scan_claude(
                projects, at(0), at(0) + dt.timedelta(days=1)
            )

            paths = sorted((e.session, e.path, e.new) for e in events)
            self.assertEqual(
                paths,
                [
                    ("sess", "/repo/Makefile", "after"),
                    ("sess/agent-aa", "/repo/notes.md", "two"),
                ],
            )
            self.assertEqual(labels["sess"], "Repo cleanup")
            self.assertEqual(len(commands), 1)
            self.assertTrue(commands[0].staged_everything)


class AntigravityDecodingTests(unittest.TestCase):
    @staticmethod
    def _varint(value: int) -> bytes:
        out = bytearray()
        while True:
            byte = value & 0x7F
            value >>= 7
            out.append(byte | (0x80 if value else 0))
            if not value:
                return bytes(out)

    def _metadata(self, seconds: int, tool: str, args: dict[str, object]) -> bytes:
        inner = b"\x08" + self._varint(seconds)
        stamp = b"\x0a" + self._varint(len(inner)) + inner
        payload = json.dumps(args).encode("utf-8")
        call = (
            b"call_13646527514752439812"
            + b"\x12"
            + bytes([len(tool)])
            + tool.encode("ascii")
            + b"\x1a"
            + self._varint(len(payload))
            + payload
        )
        return stamp + b"\x22" + self._varint(len(call)) + call

    def test_decode_step_time_reads_the_leading_timestamp(self) -> None:
        blob = self._metadata(1798535000, "read_file", {"Path": "/repo/a.swift"})
        self.assertEqual(
            audit.decode_step_time(blob),
            dt.datetime.fromtimestamp(1798535000, UTC),
        )
        self.assertIsNone(audit.decode_step_time(b""))
        self.assertIsNone(audit.decode_step_time(b"\x99nonsense"))

    def test_decode_tool_calls_recovers_the_edit_arguments(self) -> None:
        blob = self._metadata(
            1798535100,
            "edit_file",
            {"Path": "/repo/a.swift", "Target": "let a = 1", "Replacement": "let a = 2"},
        )
        calls = audit.decode_tool_calls(blob)
        self.assertEqual(len(calls), 1)
        name, args = calls[0]
        self.assertEqual(name, "edit_file")
        edits = audit._edits_from_antigravity_call(name, args)
        self.assertEqual(
            edits,
            [
                audit.ParsedEdit(
                    path="/repo/a.swift",
                    kind=audit.KIND_REPLACE,
                    old="let a = 1",
                    new="let a = 2",
                )
            ],
        )

    def test_run_command_steps_are_parsed_for_heredoc_edits(self) -> None:
        edits = audit._edits_from_antigravity_call(
            "run_command",
            {"CommandLine": "cat > a.md <<'MD'\nfresh\nMD\n"},
        )
        self.assertEqual([(e.path, e.new) for e in edits], [("a.md", "fresh\n")])


class PresenceTests(unittest.TestCase):
    def test_exact_and_partial_presence(self) -> None:
        text = "alpha line that is long\nbeta line that is long\n"
        self.assertEqual(audit.presence_ratio("alpha line that is long", text), 1.0)
        self.assertEqual(
            audit.presence_ratio("alpha line that is long\nmissing line entirely", text),
            0.5,
        )
        self.assertEqual(audit.presence_ratio("nothing of this is here", text), 0.0)
        self.assertEqual(audit.presence_ratio("anything", None), 0.0)
        self.assertEqual(audit.presence_ratio("", text), 1.0)

    def test_indentation_does_not_count_as_a_loss(self) -> None:
        text = "        .presentationDetents([.height(292)])\n"
        self.assertEqual(audit.presence_ratio(".presentationDetents([.height(292)])", text), 1.0)

    def test_short_lines_do_not_decide_survival(self) -> None:
        fragment = "}\n)\nthis line is long enough to count\n"
        text = "this line is long enough to count\n"
        self.assertEqual(audit.presence_ratio(fragment, text), 1.0)

    def test_missing_fragment_points_at_the_first_absent_line(self) -> None:
        fragment = "kept line that is long\nlost line that is long\n"
        text = "kept line that is long\n"
        self.assertEqual(
            audit.missing_fragment(fragment, text, 80), "lost line that is long"
        )


class FindingTests(unittest.TestCase):
    def test_collisions_only_fire_across_families_inside_the_window(self) -> None:
        events = [
            event(audit.FAMILY_CLAUDE, "c1", at(10, 0), "a.swift", new="one"),
            event(audit.FAMILY_ANTIGRAVITY, "g1", at(10, 20), "a.swift", new="two"),
            event(audit.FAMILY_CLAUDE, "c1", at(12, 0), "b.swift", new="three"),
            event(audit.FAMILY_ANTIGRAVITY, "g1", at(14, 0), "b.swift", new="four"),
            event(audit.FAMILY_CLAUDE, "c2", at(15, 0), "c.swift", new="five"),
        ]
        found = audit.find_collisions(events, dt.timedelta(minutes=30), UTC)
        self.assertEqual([f["file"] for f in found], ["a.swift"])
        self.assertEqual(found[0]["gap_seconds"], 1200)
        self.assertEqual(
            [t["family"] for t in found[0]["touches"]],
            [audit.FAMILY_CLAUDE, audit.FAMILY_ANTIGRAVITY],
        )

    def test_superseded_by_the_same_session_is_not_a_loss(self) -> None:
        first = event(audit.FAMILY_CLAUDE, "c1", at(10), "a.swift", new="draft line here")
        second = event(
            audit.FAMILY_CLAUDE, "c1", at(11), "a.swift", old="draft line here", new="final"
        )
        self.assertIs(audit.find_superseder(first, [first, second]), second)

    def test_superseder_reports_the_other_session(self) -> None:
        mine = event(audit.FAMILY_CLAUDE, "c1", at(10), "a.swift", new="my own new line")
        theirs = event(
            audit.FAMILY_ANTIGRAVITY, "g1", at(10, 15), "a.swift", old="my own new line", new="x"
        )
        found = audit.find_superseder(mine, [mine, theirs])
        self.assertIsNotNone(found)
        self.assertEqual(found.family, audit.FAMILY_ANTIGRAVITY)

    def test_match_commit_authors_prefers_the_call_quoting_the_subject(self) -> None:
        commit = audit.CommitInfo(sha="a" * 40, when=at(10, 0, 30), subject="fix: a real subject")
        far = audit.CommitCommand(
            session="c1", label="", when=at(10, 0, 10), command="git commit -m other", staged_everything=False
        )
        near = audit.CommitCommand(
            session="c2",
            label="",
            when=at(10, 0, 20),
            command="git add -A && git commit -m 'fix: a real subject'",
            staged_everything=True,
        )
        self.assertIs(audit.match_commit_authors([far, near], commit), near)

    def test_commit_dated_before_the_shell_call_is_not_matched(self) -> None:
        commit = audit.CommitInfo(sha="b" * 40, when=at(9), subject="s")
        command = audit.CommitCommand(
            session="c1", label="", when=at(10), command="git commit", staged_everything=False
        )
        self.assertIsNone(audit.match_commit_authors([command], commit))


class GitBackedTests(unittest.TestCase):
    """End to end over a throwaway repo. The real home directory is never read."""

    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self._tmp.name) / "repo"
        self.repo.mkdir()
        self._git("init", "-q", "-b", "main")
        self._git("config", "user.email", "tester@example.invalid")
        self._git("config", "user.name", "Tester")
        self._git("config", "commit.gpgsign", "false")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _git(self, *args: str) -> str:
        proc = subprocess.run(
            ["git", "-C", str(self.repo), *args],
            check=True,
            capture_output=True,
            text=True,
        )
        return proc.stdout

    def _commit(self, message: str) -> str:
        self._git("add", "-A")
        self._git("commit", "-q", "-m", message)
        return self._git("rev-parse", "HEAD").strip()

    def test_lost_edit_is_reported_and_surviving_edit_is_not(self) -> None:
        kept = "let keptLineThatIsLong = 1"
        lost = "let lostLineThatIsLong = 2"
        (self.repo / "App.swift").write_text(f"{kept}\n{lost}\n", encoding="utf-8")
        self._commit("feat: both lines")
        (self.repo / "App.swift").write_text(f"{kept}\n", encoding="utf-8")

        git = audit.GitRepo(self.repo)
        commits: list[audit.CommitInfo] = []
        events = [
            event(audit.FAMILY_CLAUDE, "c1", at(10), "App.swift", new=kept),
            event(audit.FAMILY_CLAUDE, "c2", at(10, 5), "App.swift", new=lost),
        ]
        found = audit.find_lost_edits(events, git, commits, UTC, 80)
        git.close()
        self.assertEqual([f["session"] for f in found], ["c2"])
        self.assertEqual(found[0]["missing"], lost)
        self.assertTrue(found[0]["file_in_tree"])

    def test_edit_that_only_lives_in_a_commit_is_not_reported_as_lost(self) -> None:
        line = "let committedLineThatIsLong = 3"
        (self.repo / "App.swift").write_text(f"{line}\n", encoding="utf-8")
        sha = self._commit("feat: committed line")
        (self.repo / "App.swift").write_text("let somethingElseEntirely = 4\n", encoding="utf-8")

        git = audit.GitRepo(self.repo)
        commits = [
            audit.CommitInfo(sha=sha, when=at(11), subject="feat: committed line", paths=["App.swift"])
        ]
        events = [event(audit.FAMILY_CLAUDE, "c1", at(10), "App.swift", new=line)]
        found = audit.find_lost_edits(events, git, commits, UTC, 80)
        git.close()
        self.assertEqual(found, [])

    def test_a_commit_carrying_another_sessions_work_is_flagged(self) -> None:
        (self.repo / "base.txt").write_text("starting point for the file\n", encoding="utf-8")
        self._commit("chore: base")

        mine = "my own change that is long"
        theirs = "their parallel change that is long"
        (self.repo / "base.txt").write_text(
            f"starting point for the file\n{mine}\n", encoding="utf-8"
        )
        (self.repo / "other.txt").write_text(f"{theirs}\n", encoding="utf-8")
        sha = self._commit("feat: only mentions my own change")

        git = audit.GitRepo(self.repo)
        commits = [
            audit.CommitInfo(
                sha=sha,
                when=at(12, 0, 10),
                subject="feat: only mentions my own change",
                paths=["base.txt", "other.txt"],
            )
        ]
        events = [
            event(audit.FAMILY_CLAUDE, "mine", at(11, 50), "base.txt", new=mine),
            event(audit.FAMILY_CLAUDE, "theirs", at(11, 55), "other.txt", new=theirs),
        ]
        commands = [
            audit.CommitCommand(
                session="mine",
                label="",
                when=at(12),
                command="git add -A && git commit -q -m 'feat: only mentions my own change'",
                staged_everything=True,
            )
        ]
        found = audit.find_swallowed_commits(events, commands, commits, git, UTC)
        git.close()
        self.assertEqual(len(found), 1)
        self.assertEqual(found[0]["committed_by"], "claude/mine")
        self.assertTrue(found[0]["staged_everything"])
        self.assertEqual(found[0]["confidence"], "high")
        self.assertEqual(
            [(w["session"], w["files"]) for w in found[0]["foreign_work"]],
            [("theirs", ["other.txt"])],
        )

    def test_a_commit_the_other_family_ran_itself_is_not_flagged(self) -> None:
        (self.repo / "base.txt").write_text("starting point for the file\n", encoding="utf-8")
        self._commit("chore: base")
        theirs = "their parallel change that is long"
        (self.repo / "base.txt").write_text(
            f"starting point for the file\n{theirs}\n", encoding="utf-8"
        )
        sha = self._commit("feat: their own change")

        git = audit.GitRepo(self.repo)
        commits = [
            audit.CommitInfo(
                sha=sha, when=at(12, 0, 10), subject="feat: their own change", paths=["base.txt"]
            )
        ]
        events = [event(audit.FAMILY_ANTIGRAVITY, "g1", at(11, 50), "base.txt", new=theirs)]
        commands = [
            audit.CommitCommand(
                session="g1",
                label="",
                when=at(12),
                command="git add base.txt && git commit -m 'feat: their own change'",
                staged_everything=False,
                family=audit.FAMILY_ANTIGRAVITY,
            )
        ]
        found = audit.find_swallowed_commits(events, commands, commits, git, UTC)
        git.close()
        self.assertEqual(found, [])

    def test_a_commit_holding_only_its_own_work_is_not_flagged(self) -> None:
        (self.repo / "base.txt").write_text("starting point for the file\n", encoding="utf-8")
        self._commit("chore: base")
        mine = "my own change that is long"
        (self.repo / "base.txt").write_text(
            f"starting point for the file\n{mine}\n", encoding="utf-8"
        )
        sha = self._commit("feat: my own change")

        git = audit.GitRepo(self.repo)
        commits = [
            audit.CommitInfo(sha=sha, when=at(12, 0, 10), subject="feat: my own change", paths=["base.txt"])
        ]
        events = [event(audit.FAMILY_CLAUDE, "mine", at(11, 50), "base.txt", new=mine)]
        commands = [
            audit.CommitCommand(
                session="mine",
                label="",
                when=at(12),
                command="git commit -q -m 'feat: my own change'",
                staged_everything=False,
            )
        ]
        found = audit.find_swallowed_commits(events, commands, commits, git, UTC)
        git.close()
        self.assertEqual(found, [])

    def test_commits_between_lists_the_files_it_touched(self) -> None:
        (self.repo / "one.txt").write_text("one\n", encoding="utf-8")
        (self.repo / "two.txt").write_text("two\n", encoding="utf-8")
        sha = self._commit("chore: two files")

        git = audit.GitRepo(self.repo)
        lo = dt.datetime.now(UTC) - dt.timedelta(hours=1)
        hi = dt.datetime.now(UTC) + dt.timedelta(hours=1)
        commits = git.commits_between(lo, hi, "main")
        git.close()
        self.assertEqual([c.sha for c in commits], [sha])
        self.assertEqual(sorted(commits[0].paths), ["one.txt", "two.txt"])


class WindowTests(unittest.TestCase):
    def test_day_window_is_the_local_day_expressed_in_utc(self) -> None:
        tz = dt.timezone(dt.timedelta(hours=8))
        lo, hi = audit.day_window(dt.date(2026, 12, 30), tz)
        self.assertEqual(lo, dt.datetime(2026, 12, 29, 16, 0, tzinfo=UTC))
        self.assertEqual(hi, dt.datetime(2026, 12, 30, 16, 0, tzinfo=UTC))

    def test_parse_day_accepts_keywords_and_dates(self) -> None:
        tz = dt.timezone.utc
        self.assertEqual(audit.parse_day("2026-12-30", tz), dt.date(2026, 12, 30))
        self.assertEqual(audit.parse_day("today", tz), dt.datetime.now(tz).date())
        self.assertEqual(
            audit.parse_day("yesterday", tz),
            dt.datetime.now(tz).date() - dt.timedelta(days=1),
        )
        with self.assertRaises(ValueError):
            audit.parse_day("not-a-day", tz)

    def test_project_slug_matches_the_transcript_directory_name(self) -> None:
        self.assertEqual(
            audit.project_slug(Path("/Users/example/Projects/antigravity-remote")),
            "-Users-example-Projects-antigravity-remote",
        )


class RenderingTests(unittest.TestCase):
    def test_clean_report_renders_and_exits_zero(self) -> None:
        report = audit.AuditReport(
            day="2026-12-30",
            window_start="2026-12-29T16:00:00+00:00",
            window_end="2026-12-30T16:00:00+00:00",
            repo="~/Projects/antigravity-remote",
            events_audited=12,
        )
        text = audit.render_text(report, 25)
        self.assertIn("Clean.", text)
        self.assertEqual(report.finding_count, 0)
        self.assertIn("none inside the window", text)

    def test_report_to_dict_is_json_serialisable(self) -> None:
        report = audit.AuditReport(
            day="2026-12-30",
            window_start="a",
            window_end="b",
            repo="~/repo",
            lost_edits=[{"file": "a.swift"}],
        )
        payload = json.loads(json.dumps(audit.report_to_dict(report)))
        self.assertEqual(payload["finding_count"], 1)
        self.assertEqual(payload["lost_edits"][0]["file"], "a.swift")

    def test_tilde_hides_the_home_directory(self) -> None:
        self.assertEqual(audit.tilde(Path.home() / "Projects" / "x"), "~/Projects/x")
        self.assertEqual(audit.tilde("/opt/elsewhere"), "/opt/elsewhere")


if __name__ == "__main__":
    unittest.main()
