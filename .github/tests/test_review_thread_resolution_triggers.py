#!/usr/bin/env python3
"""Review Thread Resolution の起動条件に PR のイベントを流し、run とジョブができるかを確かめる。

issue_comment は既定のブランチで走るので、購読すると main に run ができる。
pull_request_review_comment は、スレッドへの返信1件で pull_request_review と2本目の run を作る。
base を main に付け替えたときは head が変わらず、pull_request の edited しか来ない。
ボットの本文の無いレビューも評価する。スレッドへの返信か、本文を省いて新しい指摘を付けた
レビューかは、イベントの中身では区別できず、マージキューも無いので if で飛ばさない。
直す前の定義、edited 欠落、本文の無いボットのレビューを飛ばす if を負の対照として再生する。
PyYAML は使わない（CI の python3 に無いことがある）。
"""

from __future__ import annotations

import re
import unittest
from dataclasses import dataclass
from pathlib import Path
from typing import Literal

WORKFLOW = (
    Path(__file__).resolve().parent.parent
    / "workflows"
    / "review-thread-resolution.yml"
)

Outcome = Literal["evaluated", "skipped", "no run"]

BEFORE = """\
name: Review Thread Resolution

on:
  pull_request_review:
    types: [submitted, edited, dismissed]
  pull_request_review_comment:
    types: [created, edited, deleted]
  issue_comment:
    types: [created, edited, deleted]
  schedule:
    - cron: "17 18 * * *"
  workflow_dispatch:
    inputs:
      pr_number:
        description: PR number to refresh. Leave empty to refresh all open main PRs.
        required: false
        type: string
      wait_for_other_checks:
        description: Wait for other PR checks before evaluating review threads.
        required: false
        default: true
        type: boolean

jobs:
  refresh:
    uses: j5ik2o/ci/.github/workflows/review-thread-resolution.yml@v1
    permissions:
      contents: read
      checks: write
      statuses: write
      issues: read
      pull-requests: read
    with:
      pr_number: ${{ inputs.pr_number }}
      wait_for_other_checks: ${{ inputs.wait_for_other_checks }}
      base_branch: main
      required_context: Check unresolved comments
      # Publish the status on Dependabot PRs too, so that a required status does not leave them waiting.
      skip_status_for_dependabot: "false"
      ci_ref: v1
"""

SKIP_BOT_NO_BODY_IF = (
    "${{ !(github.event.sender.type == 'Bot' && github.event_name == 'pull_request_review'"
    " && github.event.action == 'submitted' && !github.event.review.body) }}"
)

TOKEN = re.compile(
    r"\s*(?:(?P<str>'(?:[^']|'')*')|(?P<op>&&|\|\||==|!=|[!().])|(?P<name>[A-Za-z_][A-Za-z0-9_-]*))"
)


@dataclass(frozen=True)
class WorkflowDefinition:
    triggers: dict[str, set[str] | None]
    branches: dict[str, list[str]]
    job_if: str


class Expression:
    """起動条件で使う分だけの GitHub Actions の式（!、&&、||、==、!=、括弧、文字列、プロパティ）。"""

    def __init__(self, text: str, context: dict):
        text = text.strip()
        if text.startswith("${{") and text.endswith("}}"):
            text = text[3:-2]
        self.tokens: list[tuple[str, str]] = []
        pos, text = 0, text.strip()
        while pos < len(text):
            match = TOKEN.match(text, pos)
            if not match or match.lastgroup is None:
                raise ValueError(f"式を読めない: {text[pos : pos + 20]!r}")
            self.tokens.append((match.lastgroup, match.group(match.lastgroup)))
            pos = match.end()
        self.pos = 0
        self.context = context

    def peek(self) -> str | None:
        return self.tokens[self.pos][1] if self.pos < len(self.tokens) else None

    def take(self, expected: str | None = None) -> tuple[str, str]:
        token = self.tokens[self.pos]
        if expected is not None and token[1] != expected:
            raise ValueError(f"{expected!r} のはずが {token[1]!r}")
        self.pos += 1
        return token

    def value(self):
        result = self.disjunction()
        if self.pos != len(self.tokens):
            raise ValueError(f"余った字句 {self.peek()!r}")
        return result

    def disjunction(self):
        result = self.conjunction()
        while self.peek() == "||":
            self.take()
            right = self.conjunction()
            result = result if truthy(result) else right
        return result

    def conjunction(self):
        result = self.unary()
        while self.peek() == "&&":
            self.take()
            right = self.unary()
            result = right if truthy(result) else result
        return result

    def unary(self):
        if self.peek() == "!":
            self.take()
            return not truthy(self.unary())
        left = self.primary()
        if self.peek() in ("==", "!="):
            op = self.take()[1]
            equal = loose_equal(left, self.primary())
            return equal if op == "==" else not equal
        return left

    def primary(self):
        kind, text = self.take()
        if text == "(":
            result = self.disjunction()
            self.take(")")
            return result
        if kind == "str":
            return text[1:-1].replace("''", "'")
        if text in ("true", "false", "null"):
            return {"true": True, "false": False, "null": None}[text]
        result = self.context.get(text)
        while self.peek() == ".":
            self.take()
            key = self.take()[1]
            result = result.get(key) if isinstance(result, dict) else None
        return result


def truthy(value) -> bool:
    return value not in (None, False, 0, "")


def loose_equal(left, right) -> bool:
    if isinstance(left, str) and isinstance(right, str):
        return left.casefold() == right.casefold()
    return left == right


def evaluate(expression: str, context: dict):
    return Expression(expression, context).value()


def _parse_inline_list(raw: str) -> list[str]:
    return [item.strip().strip("'\"") for item in raw.split(",") if item.strip()]


def read_definition(text: str) -> WorkflowDefinition:
    """ワークフローの on: の購読（types / branches を含む）と、refresh ジョブの if を取り出す。"""
    on_match = re.search(r"^on:\n((?:[ #].*\n|\n)*)", text, re.MULTILINE)
    if on_match is None:
        raise ValueError("on: ブロックが見つからない")
    on_block = on_match.group(1)

    triggers: dict[str, set[str] | None] = {}
    branches: dict[str, list[str]] = {}
    current_event: str | None = None
    for line in on_block.splitlines():
        event_match = re.match(r"^  ([a-z_]+):", line)
        if event_match:
            current_event = event_match.group(1)
            triggers[current_event] = None
            continue
        if current_event is None:
            continue
        types_match = re.match(r"^    types:\s*\[([^\]]*)\]", line)
        if types_match:
            triggers[current_event] = set(_parse_inline_list(types_match.group(1)))
            continue
        branches_match = re.match(r"^    branches:\s*\[([^\]]*)\]", line)
        if branches_match:
            branches[current_event] = _parse_inline_list(branches_match.group(1))

    refresh_match = re.search(r"^  refresh:\n((?:    .*\n|\n)*)", text, re.MULTILINE)
    if refresh_match is None:
        raise ValueError("jobs.refresh が見つからない")
    block = refresh_match.group(1)
    folded = re.search(r"^    if: >-\n((?:      .*\n)+)", block, re.MULTILINE)
    inline = re.search(r"^    if:\s*(.+)$", block, re.MULTILINE)
    if folded:
        job_if = " ".join(line.strip() for line in folded.group(1).splitlines())
    elif inline:
        job_if = inline.group(1).strip()
    else:
        job_if = "${{ true }}"
    return WorkflowDefinition(triggers=triggers, branches=branches, job_if=job_if)


def sender(login: str) -> dict:
    return {"login": login, "type": "Bot" if login.endswith("[bot]") else "User"}


def pr_event(
    action: str, login: str, changes: dict | None = None
) -> tuple[str, dict]:
    payload: dict = {
        "action": action,
        "sender": sender(login),
        "pull_request": {"number": 42},
    }
    if changes is not None:
        payload["changes"] = changes
    return "pull_request", payload


def review(action: str, login: str, body: str | None) -> tuple[str, dict]:
    payload = {"pull_request": {"number": 42}, "review": {"body": body}}
    return "pull_request_review", {
        "action": action,
        "sender": sender(login),
        **payload,
    }


def review_comment(action: str, login: str) -> tuple[str, dict]:
    payload = {
        "pull_request": {"number": 42},
        "comment": {"user": {"login": login}, "body": "x"},
    }
    return "pull_request_review_comment", {
        "action": action,
        "sender": sender(login),
        **payload,
    }


def comment(action: str, login: str, body: str) -> tuple[str, dict]:
    payload = {
        "issue": {"number": 42, "pull_request": {"url": "u"}},
        "comment": {"user": {"login": login}, "body": body},
    }
    return "issue_comment", {"action": action, "sender": sender(login), **payload}


def other(event_name: str, login: str) -> tuple[str, dict]:
    return event_name, {"sender": sender(login)}


RETARGET = {"base": {"ref": {"from": "develop"}, "sha": {"from": "0" * 40}}}
BODY_EDIT = {"body": {"from": "old"}}
TITLE_EDIT = {"title": {"from": "old"}}
CODERABBIT = "coderabbitai[bot]"
SUMMARY = "<!-- This is an auto-generated comment: summarize by coderabbit.ai -->\nWalkthrough"

EVENTS: list[tuple[str, tuple[str, dict], Outcome | tuple[Outcome, ...]]] = [
    ("人の push", pr_event("synchronize", "j5ik2o"), "evaluated"),
    ("ボットの push", pr_event("synchronize", "dependabot[bot]"), "evaluated"),
    ("PR を開く", pr_event("opened", "j5ik2o"), "evaluated"),
    ("PR を開き直す", pr_event("reopened", "j5ik2o"), "evaluated"),
    ("base を main に付け替える", pr_event("edited", "j5ik2o", RETARGET), "evaluated"),
    ("PR の本文の編集", pr_event("edited", CODERABBIT, BODY_EDIT), ("skipped", "no run")),
    ("PR のタイトルの編集", pr_event("edited", "j5ik2o", TITLE_EDIT), ("skipped", "no run")),
    ("ボットの本文のあるレビュー", review("submitted", CODERABBIT, "Actionable comments posted: 2"), "evaluated"),
    ("スレッドへの返信（本文の無いレビュー）", review("submitted", CODERABBIT, None), "evaluated"),
    ("ボットの本文が空のレビュー", review("submitted", CODERABBIT, ""), "evaluated"),
    ("ボットのレビューの編集", review("edited", CODERABBIT, "Actionable comments posted: 2"), "evaluated"),
    ("ボットの本文の無いレビューの却下", review("dismissed", CODERABBIT, None), "evaluated"),
    ("人のスレッドへの返信", review("submitted", "j5ik2o", None), "evaluated"),
    ("人のレビューでの対応済み", review("submitted", "j5ik2o", "対応済み：直した"), "evaluated"),
    ("ボットのスレッドへの返信のコメント", review_comment("created", CODERABBIT), "no run"),
    ("人のスレッドへの返信のコメント", review_comment("created", "j5ik2o"), "no run"),
    ("人のトップレベルの対応済み", comment("created", "j5ik2o", "対応済み：直した"), "no run"),
    ("CodeRabbit の要約の編集", comment("edited", CODERABBIT, SUMMARY), "no run"),
    ("Codex のトップレベルのコメント", comment("created", "chatgpt-codex-connector[bot]", "Codex Review"), "no run"),
    ("毎日の再評価", other("schedule", "j5ik2o"), "evaluated"),
    ("手で流す評価", other("workflow_dispatch", "j5ik2o"), "evaluated"),
]


def outcome(definition: WorkflowDefinition, event: tuple[str, dict]) -> Outcome:
    event_name, payload = event
    if event_name not in definition.triggers:
        return "no run"
    allowed_types = definition.triggers[event_name]
    action = payload.get("action")
    if isinstance(action, str) and allowed_types is not None and action not in allowed_types:
        return "no run"
    context = {"github": {"event_name": event_name, "event": payload}, "inputs": {}}
    return "evaluated" if truthy(evaluate(definition.job_if, context)) else "skipped"


def violations(definition: WorkflowDefinition) -> list[str]:
    found = []
    for name, event, expected in EVENTS:
        actual = outcome(definition, event)
        allowed = (expected,) if isinstance(expected, str) else expected
        if actual not in allowed:
            expected_label = " か ".join(allowed)
            found.append(f"{name}: {actual}（期待は {expected_label}）")
    return found


class ReviewThreadResolutionTriggersTest(unittest.TestCase):
    def test_runs_only_from_pr_events_and_skips_only_non_base_pr_edits(self):
        definition = read_definition(WORKFLOW.read_text(encoding="utf-8"))
        self.assertEqual(definition.branches.get("pull_request"), ["main"])
        self.assertNotIn("issue_comment", definition.triggers)
        self.assertNotIn("pull_request_review_comment", definition.triggers)
        self.assertEqual(
            outcome(definition, pr_event("edited", CODERABBIT, BODY_EDIT)), "skipped"
        )
        self.assertEqual(
            outcome(definition, pr_event("edited", "j5ik2o", TITLE_EDIT)), "skipped"
        )
        self.assertEqual(violations(definition), [])

    def test_before_the_fix_comments_ran_on_main_and_pushes_and_retargets_got_no_status(self):
        self.assertEqual(
            violations(read_definition(BEFORE)),
            [
                "人の push: no run（期待は evaluated）",
                "ボットの push: no run（期待は evaluated）",
                "PR を開く: no run（期待は evaluated）",
                "PR を開き直す: no run（期待は evaluated）",
                "base を main に付け替える: no run（期待は evaluated）",
                "ボットのスレッドへの返信のコメント: evaluated（期待は no run）",
                "人のスレッドへの返信のコメント: evaluated（期待は no run）",
                "人のトップレベルの対応済み: evaluated（期待は no run）",
                "CodeRabbit の要約の編集: evaluated（期待は no run）",
                "Codex のトップレベルのコメント: evaluated（期待は no run）",
            ],
        )

    def test_without_edited_a_retarget_to_main_gets_no_status(self):
        definition = read_definition(WORKFLOW.read_text(encoding="utf-8"))
        without_edited = WorkflowDefinition(
            triggers={
                **definition.triggers,
                "pull_request": {"opened", "synchronize", "reopened"},
            },
            branches=definition.branches,
            job_if="${{ true }}",
        )
        self.assertEqual(
            violations(without_edited),
            ["base を main に付け替える: no run（期待は evaluated）"],
        )

    def test_skipping_bot_reviews_with_no_body_misses_new_threads(self):
        definition = read_definition(WORKFLOW.read_text(encoding="utf-8"))
        skip_bot = WorkflowDefinition(
            triggers=definition.triggers,
            branches=definition.branches,
            job_if=SKIP_BOT_NO_BODY_IF,
        )
        self.assertEqual(
            violations(skip_bot),
            [
                "PR の本文の編集: evaluated（期待は skipped か no run）",
                "PR のタイトルの編集: evaluated（期待は skipped か no run）",
                "スレッドへの返信（本文の無いレビュー）: skipped（期待は evaluated）",
                "ボットの本文が空のレビュー: skipped（期待は evaluated）",
            ],
        )


if __name__ == "__main__":
    unittest.main()
