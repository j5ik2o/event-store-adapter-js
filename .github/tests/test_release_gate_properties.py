"""関門の性質を Hypothesis で確かめる（P1・P6。除外は付けない）。

照合の相手は関門の関数ではなく、この中で別に書いた条件と semver のライブラリにする。
"""
import unittest
from dataclasses import dataclass, replace

import semver
from hypothesis import example, given, settings
from hypothesis import strategies as st

from release_test_support import PACKAGE, REPOSITORY, gate, pull

SHA = 'a' * 40
OTHER_SHAS = ('b' * 40, 'c' * 40, 'd' * 40)
SETTINGS = settings(max_examples=500, deadline=None, database=None)


def accepted(version):
    """semver として正しく、build metadata が無い。"""
    return isinstance(version, str) and semver.Version.is_valid(version) and '+' not in version


def is_release(version):
    return accepted(version) and '-' not in version


def greater(version, than):
    return semver.compare(version, than) > 0


def stable(name):
    return name.startswith('v') and is_release(name[1:])


identifiers = st.one_of(
    st.integers(0, 30).map(str),
    st.sampled_from(['snapshot', 'rc', 'alpha', 'beta', 'a-b']),
)
generated_versions = st.builds(
    lambda major, minor, patch, pre, build: f'{major}.{minor}.{patch}' + (pre and '-' + pre) + (build and '+' + build),
    st.integers(0, 6), st.integers(0, 6), st.integers(0, 6),
    st.one_of(st.just(''), st.lists(identifiers, min_size=1, max_size=3).map('.'.join)),
    st.sampled_from(['', '', '', 'build.1']),
)
versions = st.one_of(
    generated_versions,
    st.sampled_from(['05.2.0', '5.2', '5.2.0.0', 'v5.2.0', '']),
)
release_versions = st.builds(
    lambda *parts: '.'.join(map(str, parts)),
    st.integers(0, 6), st.integers(0, 6), st.integers(0, 6),
)


@dataclass(frozen=True)
class Case:
    """生成した事実。entries は ls-remote に出すタグ：(名前, 指すコミット, 注釈つきか)。"""
    candidate: object
    entries: tuple

    @property
    def truth(self):
        return {name: sha for name, sha, _ in self.entries}


def ls_remote(entries):
    lines = []
    for index, (name, sha, annotated) in enumerate(entries):
        if annotated:
            lines.append(f'{index:040x}\trefs/tags/{name}')
            lines.append(f'{sha}\trefs/tags/{name}^{{}}')
        else:
            lines.append(f'{sha}\trefs/tags/{name}')
    return '\n'.join(lines) + '\n'


def pkg(version, extra=None):
    data = {'name': 'event-store-adapter-js'}
    if version is not None:
        data['version'] = version
    if extra:
        data.update(extra)
    return data


def make_case(parent, package, changed, pulls, entries, on_main, parents=1):
    candidate = gate.Candidate(
        repository=REPOSITORY, sha=SHA, parent=parent, package=package, changed_files=tuple(changed),
        pulls=tuple(pulls), tags=gate.remote_tags(ls_remote(entries)), on_main=on_main, parents=parents,
    )
    return Case(candidate, tuple(entries))


def make_pull(sha=SHA, ref='release/v5.3.0', repo=REPOSITORY, merged=True, base='main'):
    item = pull(sha, ref=ref, repo=repo or REPOSITORY, merged=merged, base=base)
    if repo is None:
        item = {**item, 'head': {'ref': ref, 'repo': None}}
    return item


@st.composite
def near_valid_cases(draw):
    """通る事実を作り、そこから 0〜3 か所を崩す（崩した1か所だけで拒否されるかを確かめるため）。"""
    major, minor, patch = draw(st.integers(1, 6)), draw(st.integers(0, 6)), draw(st.integers(0, 6))
    target = f'{major}.{minor}.{patch}'
    parent_version = draw(st.sampled_from([f'{target}-snapshot.0', f'{major - 1}.9.9', f'{target}-rc.1']))
    parent = pkg(parent_version)
    package = pkg(target)
    changed = [PACKAGE]
    pulls = [make_pull(ref=f'release/v{target}')]
    entries = [(f'v{major - 1}.0.0', 'b' * 40, draw(st.booleans())), ('v0.1.0', 'c' * 40, draw(st.booleans()))]
    on_main, parents = True, 1
    for change in draw(st.lists(st.sampled_from(range(15)), max_size=3)):
        if change == 0:
            on_main = False
        elif change == 1:
            parents = draw(st.sampled_from([0, 2, 3]))
        elif change == 2:
            changed = draw(st.permutations([PACKAGE, 'packages/library/src/index.ts']))
        elif change == 3:
            package = pkg(target, extra={'dependencies': {'x': '1.0.0'}})
        elif change == 4:
            pulls = pulls + [make_pull(ref=f'release/v{target}')]
        elif change == 5:
            pulls = [make_pull(ref=f'release/v{target}', repo=draw(st.sampled_from(['someone/r', None])))]
        elif change == 6:
            pulls = [make_pull(ref=draw(st.sampled_from([f'release/V{target}', 'feature/x', f'release/v{target}.1'])))]
        elif change == 7:
            pulls = [make_pull(ref=f'release/v{target}', merged=False)]
        elif change == 8:
            pulls = [make_pull(ref=f'release/v{target}', base='develop')]
        elif change == 9:
            pulls = [make_pull(sha='d' * 40, ref=f'release/v{target}')]
        elif change == 10:
            pulls = []
        elif change == 11:
            newer = draw(st.sampled_from([target, f'{major}.{minor}.{patch + 1}', f'{major + 1}.0.0']))
            entries = entries + [(f'v{newer}', draw(st.sampled_from(OTHER_SHAS)), draw(st.booleans()))]
        elif change == 12:
            entries = entries + [(f'v{target}', draw(st.sampled_from((SHA,) + OTHER_SHAS)), draw(st.booleans()))]
        elif change == 13:
            entries = entries + [(draw(st.sampled_from([f'V{major + 1}.0.0', f'v0{major + 1}.0.0',
                                                        f'v{major + 1}.0.0-rc.1'])), 'd' * 40, False)]
        else:
            parent = pkg(draw(st.sampled_from([target, f'{major + 1}.0.0', '5.x', None])))
    entries = list({name: (name, sha, annotated) for name, sha, annotated in entries}.values())
    return make_case(parent, package, changed, pulls, entries, on_main, parents)


@st.composite
def random_cases(draw):
    target = draw(st.one_of(release_versions, versions, st.none()))
    parent_version = draw(st.one_of(versions, st.just(target), st.sampled_from(['5.2.1-snapshot.0', '5.2.0', None])))
    parent = pkg(parent_version)
    extra = draw(st.sampled_from([None, None, {'dependencies': {'x': '1.0.0'}}]))
    package = pkg(target, extra=extra)
    changed = draw(st.one_of(st.just([PACKAGE]), st.lists(
        st.sampled_from([PACKAGE, 'packages/library/src/index.ts', 'package.json']), max_size=3)))
    pulls = draw(st.lists(st.builds(
        make_pull,
        sha=st.sampled_from((SHA,) + OTHER_SHAS),
        ref=st.sampled_from([f'release/v{target}', 'release/v5.3.0', 'feature/x', f'release/V{target}']),
        repo=st.sampled_from([REPOSITORY, 'someone/r', None]),
        merged=st.booleans(),
        base=st.sampled_from(['main', 'main', 'develop']),
    ), max_size=3))
    names = st.one_of(
        release_versions.map('v'.__add__),
        versions.map('v'.__add__),
        st.sampled_from(['V5.2.0', 'v05.2.0', 'v5.2.0', 'release', f'v{target}']),
    )
    tags = draw(st.dictionaries(names, st.tuples(st.sampled_from((SHA,) + OTHER_SHAS), st.booleans()), max_size=4))
    entries = [(name, sha, annotated) for name, (sha, annotated) in tags.items()]
    return make_case(parent, package, changed, pulls, entries, draw(st.booleans()),
                     draw(st.sampled_from([1, 1, 2])))


def cases():
    return st.one_of(near_valid_cases(), random_cases())


def outcome(mode, candidate, tag=None):
    try:
        return ('tag', gate.check_candidate(mode, candidate, tag))
    except gate.GateError:
        return ('error', None)


def without_tag(candidate, tag):
    return replace(candidate, tags={name: sha for name, sha in candidate.tags.items() if name != tag})


GOOD = make_case(
    pkg('5.2.1-snapshot.0'), pkg('5.3.0'), [PACKAGE], [make_pull()],
    [('v5.2.0', 'c' * 40, True), ('v5.1.0', 'b' * 40, False)], True,
)
EXAMPLES = (
    GOOD,
    replace(GOOD, candidate=replace(GOOD.candidate, on_main=False)),
    make_case(pkg('5.2.1-snapshot.0'), pkg('5.3.0'), [PACKAGE], [make_pull()],
              [('V5.4.0', 'c' * 40, False), ('v05.4.0', 'b' * 40, True), ('v5.2.0', 'b' * 40, False)], True),
    make_case(pkg('5.2.1-snapshot.0'), pkg('5.3.0'), [PACKAGE], [make_pull()], [('v5.3.0', SHA, True)], True),
    make_case(pkg('5.2.1-snapshot.0'), pkg('5.3.0'), [PACKAGE], [make_pull()],
              [('v5.3.0', SHA, True), ('v5.4.0', 'f' * 40, True)], True),
    make_case(pkg('5.2.1-snapshot.0'), pkg('5.3.0'), [PACKAGE], [make_pull()], [('v5.3.0', 'b' * 40, False)], True),
    make_case(pkg('5.2.1-snapshot.0'), pkg('5.3.0'), [PACKAGE], [make_pull()], [('v5.3.1', 'b' * 40, True)], True),
    make_case(pkg('5.2.1-snapshot.0'), pkg('5.3.0'), [PACKAGE], [make_pull()], [], True, parents=2),
    make_case(pkg('5.2.1-snapshot.0'), pkg('5.3.0'), [PACKAGE], [make_pull(repo='someone/r')], [], True),
    make_case(pkg('5.2.1-snapshot.0'), pkg('5.3.0'), [PACKAGE], [make_pull(repo=None)], [], True),
    make_case(pkg('5.2.1-snapshot.0'), pkg('5.3.0'), [PACKAGE], [make_pull(), make_pull()], [], True),
    make_case(pkg('5.2.1-snapshot.0'), pkg('5.3.0'), [PACKAGE, 'packages/library/src/index.ts'], [make_pull()], [], True),
    make_case(pkg('5.3.1'), pkg('5.3.0'), [PACKAGE], [make_pull()], [], True),
)


def with_examples(test):
    for case in EXAMPLES:
        test = example(case)(test)
    return test


class ReleaseGatePropertiesTest(unittest.TestCase):
    def test_p1_a_tag_is_returned_only_for_the_squash_of_a_version_pull_request(self):
        returned = []

        @SETTINGS
        @given(cases())
        @with_examples
        def prop(case):
            candidate = case.candidate
            self.assertEqual(candidate.tags, case.truth)
            result = outcome('tag', candidate)
            if result[0] == 'error' or result[1] is None:
                return
            returned.append(result[1])
            self.assertTrue(candidate.on_main)
            self.assertEqual(candidate.parents, 1)
            self.assertEqual(list(candidate.changed_files), [PACKAGE])
            before = candidate.parent.get('version')
            after = candidate.package.get('version')
            self.assertEqual({**candidate.parent, 'version': after}, candidate.package)
            self.assertTrue(is_release(after), after)
            self.assertTrue(accepted(before), before)
            self.assertTrue(greater(after, before))
            self.assertEqual(result[1], 'v' + after)
            merges = [
                p for p in candidate.pulls
                if p['merged_at'] and p['merge_commit_sha'] == SHA and p['base']['ref'] == 'main'
                and p['head']['ref'] == 'release/v' + after and p['head']['repo'] is not None
                and p['head']['repo']['full_name'] == REPOSITORY
            ]
            self.assertEqual(len(merges), 1)
            for name in case.truth:
                if stable(name) and name != result[1]:
                    self.assertTrue(greater(after, name[1:]), name)
            self.assertNotIn(result[1], case.truth)

        prop()
        self.assertGreater(len(returned), 0)

    def test_p6_an_existing_tag_is_a_no_op_on_the_same_commit_and_an_error_on_another(self):
        @SETTINGS
        @given(cases(), st.sampled_from(('absent', SHA) + OTHER_SHAS), st.booleans())
        @example(GOOD, SHA, True)
        @example(GOOD, 'b' * 40, False)
        @example(
            make_case(pkg('5.2.1-snapshot.0'), pkg('5.3.0'), [PACKAGE], [make_pull()],
                      [('v5.3.0', SHA, True), ('v5.4.0', 'f' * 40, True)], True),
            SHA, True,
        )
        def prop(case, remote, annotated):
            candidate = case.candidate
            before = candidate.parent.get('version')
            after = candidate.package.get('version')
            if before != after and is_release(after) and case.truth.get('v' + after) == SHA:
                self.assertEqual(outcome('tag', candidate), ('tag', None))
            base = outcome('tag', candidate)
            if base[0] != 'tag' or base[1] is None:
                return
            tag = base[1]
            if remote == 'absent':
                self.assertEqual(outcome('tag', without_tag(candidate, tag)), ('tag', tag))
                return
            entries = [entry for entry in case.entries if entry[0] != tag] + [(tag, remote, annotated)]
            again = replace(candidate, tags=gate.remote_tags(ls_remote(entries)))
            self.assertEqual(outcome('tag', again), ('tag', None) if remote == SHA else ('error', None))

        prop()


if __name__ == '__main__':
    unittest.main()
