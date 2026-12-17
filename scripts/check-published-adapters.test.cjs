const test = require('node:test');
const assert = require('node:assert/strict');
const { mkdtempSync, mkdirSync, writeFileSync, copyFileSync, existsSync, rmSync } = require('node:fs');
const { tmpdir } = require('node:os');
const { join } = require('node:path');
const { spawnSync } = require('node:child_process');

// The curl stub serves the pub.dev metadata and records the archive download.
// That tells "checked" from "skipped" without network access.
const CURL_STUB = `#!/usr/bin/env bash
while [ $# -gt 1 ]; do
  [ "$1" = -o ] && out="$2"
  shift
done
if [ "$1" = stub://archive ]; then
  touch "$STUB_ROOT/archive-requested"
  exec tar -czf "$out" -C "$STUB_ROOT/archive" pubspec.yaml
fi
cp "$STUB_ROOT/meta.json" "$out"
printf 200
`;

function check({ coreVersion, changeset, constraint = '^6.5.0', analyzeExit = 0 }) {
    const root = mkdtempSync(join(tmpdir(), 'published-adapters-'));
    try {
        for (const dir of ['scripts', 'bin', 'archive', 'posthog_flutter', 'posthog_dio', '.changeset']) {
            mkdirSync(join(root, dir));
        }
        for (const name of ['check-published-adapters.sh', 'release-packages.cjs']) {
            copyFileSync(join(__dirname, name), join(root, 'scripts', name));
        }
        writeFileSync(join(root, 'pnpm-workspace.yaml'), 'packages:\n  - posthog_flutter\n  - posthog_dio\n');
        for (const name of ['posthog_flutter', 'posthog_dio']) {
            writeFileSync(join(root, name, 'package.json'), JSON.stringify({ name, version: '1.0.0' }));
        }
        writeFileSync(join(root, 'posthog_flutter', 'pubspec.yaml'), `name: posthog_flutter\nversion: ${coreVersion}\n`);
        if (changeset) writeFileSync(join(root, '.changeset', 'a.md'), `---\n${changeset}\n---\n\nsummary\n`);
        writeFileSync(
            join(root, 'meta.json'),
            JSON.stringify({
                latest: {
                    version: '0.1.0',
                    archive_url: 'stub://archive',
                    pubspec: { dependencies: { posthog_flutter: constraint } },
                },
            })
        );
        writeFileSync(join(root, 'archive', 'pubspec.yaml'), 'name: posthog_dio\nresolution: workspace\n');
        writeFileSync(join(root, 'bin', 'curl'), CURL_STUB, { mode: 0o755 });
        writeFileSync(join(root, 'bin', 'flutter'), '#!/usr/bin/env bash\n', { mode: 0o755 });
        writeFileSync(join(root, 'bin', 'dart'), `#!/usr/bin/env bash\nexit ${analyzeExit}\n`, { mode: 0o755 });
        const { status } = spawnSync('bash', [join(root, 'scripts', 'check-published-adapters.sh')], {
            encoding: 'utf8',
            env: { ...process.env, PATH: `${join(root, 'bin')}:${process.env.PATH}`, STUB_ROOT: root },
        });
        return { status, checked: existsSync(join(root, 'archive-requested')) };
    } finally {
        rmSync(root, { recursive: true, force: true });
    }
}

const skipped = { status: 0, checked: false };

test('checks the published adapters when core stays on the major they accept', () => {
    assert.equal(check({ coreVersion: '6.5.1' }).checked, true);
    assert.equal(check({ coreVersion: '6.6.0-alpha.0' }).checked, true);
    assert.equal(check({ coreVersion: '6.5.1', constraint: '>=6.5.0 <7.0.0' }).checked, true);
});

test('checks the published adapters when no pending changeset bumps core by a major', () => {
    assert.equal(check({ coreVersion: '6.5.1', changeset: '"posthog_flutter": minor' }).checked, true);
    assert.equal(check({ coreVersion: '6.5.1', changeset: '"posthog_dio": major' }).checked, true);
});

test('fails only when a published adapter does not compile', () => {
    assert.deepEqual(check({ coreVersion: '6.5.1', analyzeExit: 3 }), { status: 1, checked: true });
    assert.deepEqual(check({ coreVersion: '6.5.1', analyzeExit: 0 }), { status: 0, checked: true });
});

test('skips when a pending changeset bumps core by a major', () => {
    for (const line of ['"posthog_flutter": major', "'posthog_flutter': major", 'posthog_flutter: major']) {
        assert.deepEqual(check({ coreVersion: '6.5.1', changeset: line }), skipped, line);
    }
});

test('skips once a core major is versioned and the published adapters do not accept it', () => {
    assert.deepEqual(check({ coreVersion: '7.0.0-alpha.0' }), skipped);
    assert.deepEqual(check({ coreVersion: '7.0.0' }), skipped);
});
