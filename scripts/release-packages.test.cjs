const test = require('node:test');
const assert = require('node:assert/strict');
const { mkdtempSync, mkdirSync, writeFileSync, copyFileSync, rmSync, readFileSync } = require('node:fs');
const { tmpdir } = require('node:os');
const { join, dirname } = require('node:path');
const { execFileSync, spawnSync } = require('node:child_process');
const {
    workspacePackages,
    tagFor,
    parseTag,
    changedPackages,
    releaseCommitMessage,
    commitReleasesTag,
    requiredCoreVersion,
    pubDevHasVersion,
    missingTagTriggers,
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

function withRepo(packages, fn) {
    const root = makeRepo(packages);
    try {
        return fn(root);
    } finally {
        rmSync(root, { recursive: true, force: true });
    }
}

function parseOutput(stdout) {
    return Object.fromEntries(stdout.trim().split('\n').map(line => line.split(/=(.*)/s).slice(0, 2)));
}

function cli(root, ...args) {
    return cliWithEnv(root, {}, ...args);
}

function cliWithEnv(root, env, ...args) {
    const result = spawnSync('node', [join(root, 'scripts', 'release-packages.cjs'), ...args], {
        encoding: 'utf8',
        env: { ...process.env, ...env },
    });
    return { status: result.status, stdout: result.stdout, stderr: result.stderr };
}

test('workspacePackages lists the real repo with core first', () => {
    const packages = workspacePackages(join(__dirname, '..'));
    assert.equal(packages[0].name, 'posthog_flutter');
    assert.match(packages[0].version, /^\d+\.\d+\.\d+/);
});

test('workspacePackages puts core first and keeps workspace order for the rest', () => {
    withRepo({ posthog_http: '0.1.0', posthog_flutter: '6.1.1', posthog_dio: '0.1.0' }, root => {
        assert.deepEqual(workspacePackages(root).map(p => p.name), ['posthog_flutter', 'posthog_http', 'posthog_dio']);
    });
});

test('tagFor uses a bare tag for core and a prefixed tag for others', () => {
    assert.equal(tagFor('posthog_flutter', '6.1.2'), '6.1.2');
    assert.equal(tagFor('posthog_flutter', '6.2.0-alpha.1'), '6.2.0-alpha.1');
    assert.equal(tagFor('posthog_dio', '0.1.0'), 'posthog_dio-v0.1.0');
});

const packages = [
    { name: 'posthog_flutter', version: '6.1.1' },
    { name: 'posthog_dio', version: '0.1.0' },
];

test('parseTag resolves core, prefixed and prerelease tags', () => {
    assert.deepEqual(parseTag('6.1.2', packages), { name: 'posthog_flutter', version: '6.1.2', tag: '6.1.2' });
    assert.deepEqual(parseTag('6.2.0-alpha.1', packages).version, '6.2.0-alpha.1');
    assert.deepEqual(parseTag('posthog_dio-v0.2.0-beta.1', packages), {
        name: 'posthog_dio',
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
        name => previous[name]
    );
    assert.deepEqual(changed.map(p => p.tag), ['6.1.2', 'posthog_dio-v0.1.0']);
    assert.deepEqual(changedPackages(packages, name => ({ posthog_flutter: '6.1.1', posthog_dio: '0.1.0' })[name]), []);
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

test('requiredCoreVersion returns the core version when the release lists a core tag', () => {
    assert.equal(requiredCoreVersion('chore: release 6.1.2, posthog_dio-v0.1.0 [version bump]'), '6.1.2');
    assert.equal(requiredCoreVersion('chore: release posthog_dio-v0.1.0, 6.2.0-alpha.1 [version bump]'), '6.2.0-alpha.1');
    assert.equal(requiredCoreVersion('chore: release 6.1.2 [version bump]'), '6.1.2');
});

test('requiredCoreVersion returns nothing when the release lists only adapter tags', () => {
    assert.equal(requiredCoreVersion('chore: release posthog_dio-v0.1.0, posthog_http-v0.2.0 [version bump]'), undefined);
});

test('requiredCoreVersion rejects a commit that is not a release commit', () => {
    for (const message of ['fix: something', 'chore: release 6.1.2', '']) {
        assert.throws(() => requiredCoreVersion(message), /Not a release commit/, message);
    }
});

test('pubDevHasVersion finds an exact version in the pub.dev package response', () => {
    const json = JSON.stringify({ name: 'posthog_flutter', versions: [{ version: '6.1.1' }, { version: '6.1.2' }] });
    assert.equal(pubDevHasVersion(json, '6.1.2'), true);
    assert.equal(pubDevHasVersion(json, '6.1.3'), false);
    assert.equal(pubDevHasVersion(json, '6.1'), false);
});

test('pubDevHasVersion ignores a retracted version', () => {
    const retracted = JSON.stringify({ versions: [{ version: '6.1.2', retracted: true }] });
    const live = JSON.stringify({ versions: [{ version: '6.1.2', retracted: false }] });
    assert.equal(pubDevHasVersion(retracted, '6.1.2'), false);
    assert.equal(pubDevHasVersion(live, '6.1.2'), true);
});

test('pubDevHasVersion throws on a malformed response', () => {
    for (const json of ['', 'not json', '{}', '{"versions":{}}', 'null']) {
        assert.throws(() => pubDevHasVersion(json, '6.1.2'), /Malformed pub.dev package response/, json);
    }
});

test('missingTagTriggers returns packages with no tag trigger', () => {
    const workflow = `tags:\n  - '[0-9]+.[0-9]+.[0-9]+*'\n  - 'posthog_dio-v[0-9]+.[0-9]+.[0-9]+*'\n`;
    const pkgs = [{ name: 'posthog_flutter' }, { name: 'posthog_dio' }, { name: 'posthog_http' }];
    assert.deepEqual(missingTagTriggers(workflow, pkgs), ['posthog_http']);
});

test('publish-pub-dev.yml has a tag trigger for every workspace package', () => {
    const root = join(__dirname, '..');
    const workflow = readFileSync(join(root, '.github/workflows/publish-pub-dev.yml'), 'utf8');
    assert.deepEqual(missingTagTriggers(workflow, workspacePackages(root)), []);
});

function pinFor(coreVersion) {
    const [major, minor, patch] = coreVersion.split('.').map(Number);
    return `'>=${coreVersion} <${major}.${minor}.${patch + 1}'`;
}

test('every adapter depends on core as workspace:* in package.json and pins the current core in pubspec.yaml', () => {
    const root = join(__dirname, '..');
    const coreVersion = readFileSync(join(root, 'posthog_flutter', 'pubspec.yaml'), 'utf8').match(/^version: (\d+\.\d+\.\d+)$/m)?.[1];
    assert.ok(coreVersion, 'core pubspec version is X.Y.Z');
    const adapters = workspacePackages(root).filter(p => p.name !== 'posthog_flutter');
    assert.ok(adapters.length > 0);
    for (const { name } of adapters) {
        const manifest = JSON.parse(readFileSync(join(root, name, 'package.json'), 'utf8'));
        assert.equal(manifest.dependencies?.posthog_flutter, 'workspace:*', name);
        const constraint = readFileSync(join(root, name, 'pubspec.yaml'), 'utf8').match(/^  posthog_flutter: (.*)$/m)?.[1];
        assert.equal(constraint, pinFor(coreVersion), name);
    }
});

test('adapter API snapshots hold no core version, so a release does not change them', () => {
    const root = join(__dirname, '..');
    for (const { name } of workspacePackages(root).filter(p => p.name !== 'posthog_flutter')) {
        const { packageApi } = JSON.parse(readFileSync(join(root, 'api', `${name}.api.json`), 'utf8'));
        const core = packageApi.packageDependencies.find(d => d.packageName === 'posthog_flutter');
        assert.equal(core?.packageVersion, '<version>', name);
    }
});

const bumpScript = join(__dirname, 'bump-version.sh');

function makeBumpRepo({ coreVersion, adapterDependency = "  posthog_flutter: '>=6.5.0 <6.5.1'\n" }) {
    const root = mkdtempSync(join(tmpdir(), 'bump-version-'));
    mkdirSync(join(root, 'scripts'));
    copyFileSync(bumpScript, join(root, 'scripts', 'bump-version.sh'));
    mkdirSync(join(root, 'posthog_flutter'));
    writeFileSync(join(root, 'posthog_flutter', 'pubspec.yaml'), `name: posthog_flutter\nversion: ${coreVersion}\n`);
    mkdirSync(join(root, 'posthog_dio'));
    writeFileSync(
        join(root, 'posthog_dio', 'pubspec.yaml'),
        `name: posthog_dio\nversion: 0.1.0\n\ndependencies:\n  dio: ^5.2.0\n${adapterDependency}`
    );
    return root;
}

function bump(root, version, name) {
    const result = spawnSync('bash', [join(root, 'scripts', 'bump-version.sh'), version, name], { encoding: 'utf8' });
    return { status: result.status, stdout: result.stdout, stderr: result.stderr };
}

// bump-version.sh runs with set -x, so its trace echoes the message on stderr behind a '+'. Only the real output counts.
function assertPrintedToStderr(result, pattern) {
    assert.ok(
        result.stderr.split('\n').some(line => !line.startsWith('+') && pattern.test(line)),
        'the message was not printed to stderr'
    );
    assert.doesNotMatch(result.stdout, pattern);
}

function withBumpRepo(options, fn) {
    const root = makeBumpRepo(options);
    try {
        return fn(root);
    } finally {
        rmSync(root, { recursive: true, force: true });
    }
}

test('bump-version.sh sets an adapter to its version and pins the core version', () => {
    withBumpRepo({ coreVersion: '6.6.0' }, root => {
        assert.equal(bump(root, '0.2.0', 'posthog_dio').status, 0);
        const pubspec = readFileSync(join(root, 'posthog_dio', 'pubspec.yaml'), 'utf8');
        assert.match(pubspec, /^version: 0\.2\.0$/m);
        assert.match(pubspec, /^  posthog_flutter: '>=6\.6\.0 <6\.6\.1'$/m);
        assert.match(pubspec, /^  dio: \^5\.2\.0$/m);
    });
});

test('bump-version.sh rolls the pin upper bound over to the next patch', () => {
    withBumpRepo({ coreVersion: '6.5.9' }, root => {
        assert.equal(bump(root, '0.1.1', 'posthog_dio').status, 0);
        assert.match(readFileSync(join(root, 'posthog_dio', 'pubspec.yaml'), 'utf8'), /^  posthog_flutter: '>=6\.5\.9 <6\.5\.10'$/m);
    });
});

test('bump-version.sh rejects a core version that is not X.Y.Z and leaves the adapter alone', () => {
    withBumpRepo({ coreVersion: '6.6.0-alpha.0' }, root => {
        const before = readFileSync(join(root, 'posthog_dio', 'pubspec.yaml'), 'utf8');
        const result = bump(root, '0.2.0', 'posthog_dio');
        assert.notEqual(result.status, 0);
        assertPrintedToStderr(result, /is not X\.Y\.Z/);
        assert.equal(readFileSync(join(root, 'posthog_dio', 'pubspec.yaml'), 'utf8'), before);
    });
});

test('bump-version.sh fails when the adapter has no posthog_flutter dependency', () => {
    withBumpRepo({ coreVersion: '6.6.0', adapterDependency: '' }, root => {
        const result = bump(root, '0.2.0', 'posthog_dio');
        assert.notEqual(result.status, 0);
        assert.match(result.stderr, /no posthog_flutter dependency/);
    });
});

function addCoreVersionFiles(root) {
    const files = {
        'posthog_flutter/darwin/posthog_flutter/Sources/posthog_flutter/PostHogFlutterVersion.swift': 'let postHogFlutterVersion = "6.5.1"\n',
        'posthog_flutter/android/src/main/kotlin/com/posthog/flutter/PostHogVersion.kt': 'val postHogVersion = "6.5.1"\n',
        'posthog_flutter/lib/src/posthog_flutter_version.dart': "const postHogFlutterVersion = '6.5.1';\n",
    };
    for (const [path, content] of Object.entries(files)) {
        mkdirSync(dirname(join(root, path)), { recursive: true });
        writeFileSync(join(root, path), content);
    }
    return Object.keys(files).concat(['posthog_flutter/pubspec.yaml', 'posthog_dio/pubspec.yaml']);
}

test('bump-version.sh bumps every core version file for an X.Y.Z version', () => {
    withBumpRepo({ coreVersion: '6.5.1' }, root => {
        addCoreVersionFiles(root);
        assert.equal(bump(root, '6.6.0', 'posthog_flutter').status, 0);
        const read = path => readFileSync(join(root, path), 'utf8');
        assert.match(read('posthog_flutter/pubspec.yaml'), /^version: 6\.6\.0$/m);
        assert.match(read('posthog_flutter/darwin/posthog_flutter/Sources/posthog_flutter/PostHogFlutterVersion.swift'), /"6\.6\.0"/);
        assert.match(read('posthog_flutter/android/src/main/kotlin/com/posthog/flutter/PostHogVersion.kt'), /"6\.6\.0"/);
        assert.match(read('posthog_flutter/lib/src/posthog_flutter_version.dart'), /'6\.6\.0'/);
    });
});

test('bump-version.sh rejects a core pre-release version and changes no file', () => {
    withBumpRepo({ coreVersion: '6.5.1' }, root => {
        const files = addCoreVersionFiles(root);
        const snapshot = () => files.map(f => readFileSync(join(root, f), 'utf8'));
        const before = snapshot();
        const result = bump(root, '6.5.2-alpha.0', 'posthog_flutter');
        assert.notEqual(result.status, 0);
        assertPrintedToStderr(result, /is not X\.Y\.Z/);
        assert.deepEqual(snapshot(), before);
    });
});

test('bump-version.sh for an adapter leaves the core pubspec alone', () => {
    withBumpRepo({ coreVersion: '6.6.0' }, root => {
        const before = readFileSync(join(root, 'posthog_flutter', 'pubspec.yaml'), 'utf8');
        assert.equal(bump(root, '0.2.0', 'posthog_dio').status, 0);
        assert.equal(readFileSync(join(root, 'posthog_flutter', 'pubspec.yaml'), 'utf8'), before);
    });
});

test('cli list prints each package directory and honors --exclude-core', () => {
    withRepo({ posthog_flutter: '6.1.1', posthog_dio: '0.1.0' }, root => {
        assert.equal(cli(root, 'list').stdout, 'posthog_flutter\nposthog_dio\n');
        assert.equal(cli(root, 'list', '--exclude-core').stdout, 'posthog_dio\n');
    });
});

test('cli list --exclude-core prints nothing with only the core package', () => {
    withRepo({ posthog_flutter: '6.1.1' }, root => {
        const result = cli(root, 'list', '--exclude-core');
        assert.equal(result.status, 0);
        assert.equal(result.stdout, '');
    });
});

test('cli changed reports the core-only release as GITHUB_OUTPUT lines', () => {
    withRepo({ posthog_flutter: '6.1.1' }, root => {
        writePackage(root, 'posthog_flutter', '6.1.2');
        const result = cli(root, 'changed');
        assert.equal(result.status, 0, result.stderr);
        const output = parseOutput(result.stdout);
        assert.deepEqual(JSON.parse(output.packages), [{ name: 'posthog_flutter', version: '6.1.2', tag: '6.1.2' }]);
        assert.equal(output.packages, '[{"name":"posthog_flutter","version":"6.1.2","tag":"6.1.2"}]');
        assert.equal(output.tags, '6.1.2');
        assert.equal(output['commit-message'], 'chore: release 6.1.2 [version bump]');
        assert.equal(output.summary, 'posthog_flutter@6.1.2');
        assert.equal(output.names, 'posthog_flutter');
        assert.equal(output.versions, '6.1.2');
    });
});

test('cli changed reports two packages, core first, and excludes unchanged ones', () => {
    withRepo({ posthog_dio: '0.1.0', posthog_flutter: '6.1.1', posthog_http: '0.1.0' }, root => {
        writePackage(root, 'posthog_flutter', '6.2.0-alpha.1');
        writePackage(root, 'posthog_http', '0.2.0');
        const output = parseOutput(cli(root, 'changed').stdout);
        assert.equal(output.tags, '6.2.0-alpha.1 posthog_http-v0.2.0');
        assert.equal(output['commit-message'], 'chore: release 6.2.0-alpha.1, posthog_http-v0.2.0 [version bump]');
        assert.equal(output.summary, 'posthog_flutter@6.2.0-alpha.1, posthog_http@0.2.0');
        assert.equal(output.names, 'posthog_flutter,posthog_http');
        assert.equal(output.versions, '6.2.0-alpha.1,0.2.0');
    });
});

test('cli changed omits core when only another package changed', () => {
    withRepo({ posthog_flutter: '6.1.1', posthog_dio: '0.1.0' }, root => {
        writePackage(root, 'posthog_dio', '0.1.1');
        const output = parseOutput(cli(root, 'changed').stdout);
        assert.equal(output.names, 'posthog_dio');
        assert.equal(output['commit-message'], 'chore: release posthog_dio-v0.1.1 [version bump]');
    });
});

test('cli changed treats a package missing at HEAD as changed', () => {
    withRepo({ posthog_flutter: '6.1.1' }, root => {
        writeFileSync(join(root, 'pnpm-workspace.yaml'), 'packages:\n  - posthog_flutter\n  - posthog_dio\n');
        writePackage(root, 'posthog_dio', '0.1.0');
        assert.equal(parseOutput(cli(root, 'changed').stdout).tags, 'posthog_dio-v0.1.0');
    });
});

test('cli changed exits 1 when git fails instead of treating packages as new', () => {
    withRepo({ posthog_flutter: '6.1.1' }, root => {
        const result = cliWithEnv(root, { GIT_DIR: join(root, 'missing-git-dir') }, 'changed');
        assert.equal(result.status, 1);
        assert.equal(result.stdout, '');
    });
});

test('cli changed exits 1 with a message when no version changed', () => {
    withRepo({ posthog_flutter: '6.1.1' }, root => {
        const result = cli(root, 'changed');
        assert.equal(result.status, 1);
        assert.equal(result.stdout, '');
        assert.match(result.stderr, /No package version changed/);
    });
});

test('cli resolve-tag prints GITHUB_OUTPUT lines for known tags and rejects unknown ones', () => {
    withRepo({ posthog_flutter: '6.1.1', posthog_dio: '0.1.0' }, root => {
        assert.equal(cli(root, 'resolve-tag', '6.1.2').stdout, 'name=posthog_flutter\nversion=6.1.2\ntag=6.1.2\n');
        assert.deepEqual(parseOutput(cli(root, 'resolve-tag', 'posthog_dio-v0.1.0').stdout), {
            name: 'posthog_dio',
            version: '0.1.0',
            tag: 'posthog_dio-v0.1.0',
        });
        const unknown = cli(root, 'resolve-tag', 'posthog_http-v0.1.0');
        assert.equal(unknown.status, 1);
        assert.equal(unknown.stdout, '');
        assert.match(unknown.stderr, /Unknown release tag/);
    });
});

test('cli check-commit accepts matching commits and prints the expected form otherwise', () => {
    withRepo({ posthog_flutter: '6.1.1' }, root => {
        assert.equal(cli(root, 'check-commit', '6.1.2', 'chore: release 6.1.2 [version bump]').status, 0);
        const bad = cli(root, 'check-commit', 'posthog_dio-v1.0.0', 'chore: release posthog_dio-v1.0.0-beta.1 [version bump]');
        assert.equal(bad.status, 1);
        assert.match(bad.stderr, /chore: release posthog_dio-v1\.0\.0 \[version bump\]/);
    });
});

test('cli required-core-version prints the core version or nothing, and rejects non-release commits', () => {
    withRepo({ posthog_flutter: '6.1.1' }, root => {
        const withCore = cli(root, 'required-core-version', 'chore: release 6.1.2, posthog_dio-v0.1.0 [version bump]');
        assert.equal(withCore.status, 0, withCore.stderr);
        assert.equal(withCore.stdout, '6.1.2\n');
        const adapterOnly = cli(root, 'required-core-version', 'chore: release posthog_dio-v0.1.0 [version bump]');
        assert.equal(adapterOnly.status, 0, adapterOnly.stderr);
        assert.equal(adapterOnly.stdout, '');
        const bad = cli(root, 'required-core-version', 'fix: something');
        assert.equal(bad.status, 1);
        assert.match(bad.stderr, /Not a release commit/);
    });
});

test('cli pub-dev-has-version reads the response from stdin', () => {
    const json = JSON.stringify({ versions: [{ version: '6.1.2' }] });
    const run = (version, input) => spawnSync('node', [script, 'pub-dev-has-version', version], { input, encoding: 'utf8' });
    assert.equal(run('6.1.2', json).status, 0);
    assert.equal(run('6.1.3', json).status, 1);
    const malformed = run('6.1.2', '');
    assert.equal(malformed.status, 1);
    assert.match(malformed.stderr, /Malformed pub.dev package response/);
});

test('cli missing-tags finds the tags an earlier attempt did not push', () => {
    withRepo({ posthog_flutter: '6.1.1', posthog_dio: '0.1.0' }, root => {
        const start = git(root, 'rev-parse', 'HEAD').trim();
        const missing = ref => {
            const result = cli(root, 'missing-tags', ref);
            assert.equal(result.status, 0, result.stderr);
            return parseOutput(result.stdout);
        };
        assert.deepEqual(missing(start), { commit: '', tags: '' });

        git(root, 'commit', '-q', '--allow-empty', '-m', 'chore: release 6.1.2, posthog_dio-v0.1.1 [version bump]');
        const release = git(root, 'rev-parse', 'HEAD').trim();
        git(root, 'commit', '-q', '--allow-empty', '-m', 'fix: something');
        git(root, '-c', 'tag.gpgsign=false', 'tag', '6.1.2', release);
        assert.deepEqual(missing(start), { commit: release, tags: 'posthog_dio-v0.1.1' });
        assert.deepEqual(missing(release), { commit: '', tags: '' });

        git(root, '-c', 'tag.gpgsign=false', 'tag', 'posthog_dio-v0.1.1', release);
        assert.deepEqual(missing(start), { commit: '', tags: '' });
    });
});

test('release-state.json lists every workspace package with its tag prefix', () => {
    const root = join(__dirname, '..');
    const state = JSON.parse(readFileSync(join(root, 'scripts/release-state.json'), 'utf8'));
    assert.deepEqual(
        state.map(({ name, tagPrefix }) => ({ name, tagPrefix })),
        workspacePackages(root).map(({ name }) => ({ name, tagPrefix: tagFor(name, '') }))
    );
});
