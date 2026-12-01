const test = require('node:test');
const assert = require('node:assert/strict');
const { mkdtempSync, mkdirSync, writeFileSync, copyFileSync, rmSync } = require('node:fs');
const { tmpdir } = require('node:os');
const { join } = require('node:path');
const { execFileSync, spawnSync } = require('node:child_process');
const {
    workspacePackages,
    tagFor,
    parseTag,
    changedPackages,
    releaseCommitMessage,
    commitReleasesTag,
} = require('./release-packages.cjs');

const script = join(__dirname, 'release-packages.cjs');

function git(cwd, ...args) {
    return execFileSync('git', ['-c', 'user.name=t', '-c', 'user.email=t@example.com', '-c', 'commit.gpgsign=false', ...args], {
        cwd,
        encoding: 'utf8',
    });
}

function writePackage(root, dir, version) {
    mkdirSync(join(root, dir), { recursive: true });
    writeFileSync(join(root, dir, 'package.json'), JSON.stringify({ name: dir, version }));
}

function makeRepo(packages) {
    const root = mkdtempSync(join(tmpdir(), 'release-packages-'));
    mkdirSync(join(root, 'scripts'));
    copyFileSync(script, join(root, 'scripts', 'release-packages.cjs'));
    writeFileSync(
        join(root, 'pnpm-workspace.yaml'),
        `packages:\n${Object.keys(packages).map(dir => `  - ${dir}\n`).join('')}\nminimumReleaseAge: 10080\n`
    );
    for (const [dir, version] of Object.entries(packages)) writePackage(root, dir, version);
    git(root, 'init', '-q');
    git(root, 'add', '.');
    git(root, 'commit', '-q', '-m', 'init');
    return root;
}

function cli(root, ...args) {
    const result = spawnSync('node', [join(root, 'scripts', 'release-packages.cjs'), ...args], { encoding: 'utf8' });
    return { status: result.status, stdout: result.stdout, stderr: result.stderr };
}

test('workspacePackages lists the real repo with core first', () => {
    const packages = workspacePackages(join(__dirname, '..'));
    assert.equal(packages[0].name, 'posthog_flutter');
    assert.equal(packages[0].dir, 'posthog_flutter');
    assert.match(packages[0].version, /^\d+\.\d+\.\d+/);
});

test('workspacePackages puts core first and keeps workspace order for the rest', () => {
    const root = makeRepo({ posthog_http: '0.1.0', posthog_flutter: '6.1.1', posthog_dio: '0.1.0' });
    try {
        assert.deepEqual(workspacePackages(root).map(p => p.name), ['posthog_flutter', 'posthog_http', 'posthog_dio']);
    } finally {
        rmSync(root, { recursive: true, force: true });
    }
});

test('tagFor uses a bare tag for core and a prefixed tag for others', () => {
    assert.equal(tagFor('posthog_flutter', '6.1.2'), '6.1.2');
    assert.equal(tagFor('posthog_flutter', '6.2.0-alpha.1'), '6.2.0-alpha.1');
    assert.equal(tagFor('posthog_dio', '0.1.0'), 'posthog_dio-v0.1.0');
});

const packages = [
    { name: 'posthog_flutter', dir: 'posthog_flutter', version: '6.1.1' },
    { name: 'posthog_dio', dir: 'posthog_dio', version: '0.1.0' },
];

test('parseTag resolves core, prefixed and prerelease tags', () => {
    assert.deepEqual(parseTag('6.1.2', packages), { name: 'posthog_flutter', dir: 'posthog_flutter', version: '6.1.2', tag: '6.1.2' });
    assert.deepEqual(parseTag('6.2.0-alpha.1', packages).version, '6.2.0-alpha.1');
    assert.deepEqual(parseTag('posthog_dio-v0.2.0-beta.1', packages), {
        name: 'posthog_dio',
        dir: 'posthog_dio',
        version: '0.2.0-beta.1',
        tag: 'posthog_dio-v0.2.0-beta.1',
    });
});

test('parseTag rejects unknown tags', () => {
    for (const tag of ['posthog_http-v1.0.0', 'v6.1.2', 'foo', '6.1', 'posthog_dio-v', 'posthog_dio-vx', 'posthog_flutter-v1.0.0']) {
        assert.throws(() => parseTag(tag, packages), /Unknown release tag/, tag);
    }
});

test('changedPackages keeps only changed packages and treats a missing previous as changed', () => {
    const previous = { posthog_flutter: '6.1.1' };
    const changed = changedPackages(
        [{ ...packages[0], version: '6.1.2' }, packages[1]],
        dir => previous[dir]
    );
    assert.deepEqual(changed.map(p => p.tag), ['6.1.2', 'posthog_dio-v0.1.0']);
    assert.deepEqual(changedPackages(packages, dir => ({ posthog_flutter: '6.1.1', posthog_dio: '0.1.0' })[dir]), []);
});

test('releaseCommitMessage for core only matches the existing format', () => {
    assert.equal(
        releaseCommitMessage([{ tag: '6.1.2' }]),
        'chore: release 6.1.2 [version bump]'
    );
});

test('releaseCommitMessage joins several tags', () => {
    assert.equal(
        releaseCommitMessage([{ tag: '6.1.2' }, { tag: 'posthog_dio-v0.1.0' }]),
        'chore: release 6.1.2, posthog_dio-v0.1.0 [version bump]'
    );
});

test('commitReleasesTag matches single and multi-tag release commits', () => {
    assert.equal(commitReleasesTag('chore: release 6.1.2 [version bump]', '6.1.2'), true);
    assert.equal(commitReleasesTag('chore: release 6.1.2, posthog_dio-v0.1.0 [version bump]', 'posthog_dio-v0.1.0'), true);
    assert.equal(commitReleasesTag('chore: release 6.1.2 [version bump]', '6.1.3'), false);
    assert.equal(commitReleasesTag('fix: something', '6.1.2'), false);
});

test('commitReleasesTag does not match on a prefix of another tag', () => {
    assert.equal(
        commitReleasesTag('chore: release posthog_dio-v1.0.0-beta.1 [version bump]', 'posthog_dio-v1.0.0'),
        false
    );
    assert.equal(commitReleasesTag('chore: release 6.1.20 [version bump]', '6.1.2'), false);
    assert.equal(commitReleasesTag('chore: release 6.1.2 [version bump] extra', '6.1.2'), false);
});

test('cli list prints each package directory and honors --exclude-core', () => {
    const root = makeRepo({ posthog_flutter: '6.1.1', posthog_dio: '0.1.0' });
    try {
        assert.equal(cli(root, 'list').stdout, 'posthog_flutter\nposthog_dio\n');
        assert.equal(cli(root, 'list', '--exclude-core').stdout, 'posthog_dio\n');
    } finally {
        rmSync(root, { recursive: true, force: true });
    }
});

test('cli list --exclude-core prints nothing with only the core package', () => {
    const root = makeRepo({ posthog_flutter: '6.1.1' });
    try {
        const result = cli(root, 'list', '--exclude-core');
        assert.equal(result.status, 0);
        assert.equal(result.stdout, '');
    } finally {
        rmSync(root, { recursive: true, force: true });
    }
});

test('cli changed reports the core-only release', () => {
    const root = makeRepo({ posthog_flutter: '6.1.1' });
    try {
        writePackage(root, 'posthog_flutter', '6.1.2');
        const result = cli(root, 'changed');
        assert.equal(result.status, 0, result.stderr);
        assert.deepEqual(JSON.parse(result.stdout), {
            packages: [{ name: 'posthog_flutter', dir: 'posthog_flutter', version: '6.1.2', tag: '6.1.2' }],
            tags: '6.1.2',
            commitMessage: 'chore: release 6.1.2 [version bump]',
            summary: 'posthog_flutter@6.1.2',
            names: 'posthog_flutter',
            versions: '6.1.2',
            coreVersion: '6.1.2',
        });
    } finally {
        rmSync(root, { recursive: true, force: true });
    }
});

test('cli changed reports two packages, core first, and excludes unchanged ones', () => {
    const root = makeRepo({ posthog_dio: '0.1.0', posthog_flutter: '6.1.1', posthog_http: '0.1.0' });
    try {
        writePackage(root, 'posthog_flutter', '6.2.0-alpha.1');
        writePackage(root, 'posthog_http', '0.2.0');
        const report = JSON.parse(cli(root, 'changed').stdout);
        assert.equal(report.tags, '6.2.0-alpha.1 posthog_http-v0.2.0');
        assert.equal(report.commitMessage, 'chore: release 6.2.0-alpha.1, posthog_http-v0.2.0 [version bump]');
        assert.equal(report.summary, 'posthog_flutter@6.2.0-alpha.1, posthog_http@0.2.0');
        assert.equal(report.names, 'posthog_flutter,posthog_http');
        assert.equal(report.versions, '6.2.0-alpha.1,0.2.0');
        assert.equal(report.coreVersion, '6.2.0-alpha.1');
    } finally {
        rmSync(root, { recursive: true, force: true });
    }
});

test('cli changed leaves coreVersion empty when only another package changed', () => {
    const root = makeRepo({ posthog_flutter: '6.1.1', posthog_dio: '0.1.0' });
    try {
        writePackage(root, 'posthog_dio', '0.1.1');
        const report = JSON.parse(cli(root, 'changed').stdout);
        assert.equal(report.coreVersion, '');
        assert.equal(report.commitMessage, 'chore: release posthog_dio-v0.1.1 [version bump]');
    } finally {
        rmSync(root, { recursive: true, force: true });
    }
});

test('cli changed treats a package missing at HEAD as changed', () => {
    const root = makeRepo({ posthog_flutter: '6.1.1' });
    try {
        writeFileSync(join(root, 'pnpm-workspace.yaml'), 'packages:\n  - posthog_flutter\n  - posthog_dio\n');
        writePackage(root, 'posthog_dio', '0.1.0');
        const report = JSON.parse(cli(root, 'changed').stdout);
        assert.equal(report.tags, 'posthog_dio-v0.1.0');
    } finally {
        rmSync(root, { recursive: true, force: true });
    }
});

test('cli changed reports nothing when no version changed', () => {
    const root = makeRepo({ posthog_flutter: '6.1.1' });
    try {
        const report = JSON.parse(cli(root, 'changed').stdout);
        assert.deepEqual(report.packages, []);
        assert.equal(report.tags, '');
        assert.equal(report.coreVersion, '');
    } finally {
        rmSync(root, { recursive: true, force: true });
    }
});

test('cli resolve-tag resolves known tags and rejects unknown ones', () => {
    const root = makeRepo({ posthog_flutter: '6.1.1', posthog_dio: '0.1.0' });
    try {
        assert.deepEqual(JSON.parse(cli(root, 'resolve-tag', '6.1.2').stdout), {
            name: 'posthog_flutter',
            dir: 'posthog_flutter',
            version: '6.1.2',
            tag: '6.1.2',
        });
        assert.equal(JSON.parse(cli(root, 'resolve-tag', 'posthog_dio-v0.1.0').stdout).dir, 'posthog_dio');
        const unknown = cli(root, 'resolve-tag', 'posthog_http-v0.1.0');
        assert.equal(unknown.status, 1);
        assert.equal(unknown.stdout, '');
        assert.match(unknown.stderr, /Unknown release tag/);
    } finally {
        rmSync(root, { recursive: true, force: true });
    }
});

test('cli check-commit accepts matching commits and prints the expected form otherwise', () => {
    const root = makeRepo({ posthog_flutter: '6.1.1' });
    try {
        assert.equal(cli(root, 'check-commit', '6.1.2', 'chore: release 6.1.2 [version bump]').status, 0);
        const bad = cli(root, 'check-commit', 'posthog_dio-v1.0.0', 'chore: release posthog_dio-v1.0.0-beta.1 [version bump]');
        assert.equal(bad.status, 1);
        assert.match(bad.stderr, /chore: release posthog_dio-v1\.0\.0 \[version bump\]/);
    } finally {
        rmSync(root, { recursive: true, force: true });
    }
});
