const { readFileSync } = require('node:fs');
const { join, resolve } = require('node:path');
const { execFileSync } = require('node:child_process');

const CORE = 'posthog_flutter';
const SEMVER = '\\d+\\.\\d+\\.\\d+(?:-[0-9A-Za-z.-]+)?(?:\\+[0-9A-Za-z.-]+)?';
const BARE_TAG = new RegExp(`^(${SEMVER})$`);
const RELEASE_COMMIT = /^chore: release (.+) \[version bump\]$/;

function workspaceDirs(root) {
    const lines = readFileSync(join(root, 'pnpm-workspace.yaml'), 'utf8').split('\n');
    const dirs = [];
    let inPackages = false;
    for (const line of lines) {
        if (/^packages:\s*$/.test(line)) {
            inPackages = true;
        } else if (inPackages) {
            const entry = /^\s+-\s+['"]?([^'"\s#]+)['"]?\s*(?:#.*)?$/.exec(line);
            if (entry) dirs.push(entry[1]);
            else if (/^\S/.test(line)) inPackages = false;
        }
    }
    return dirs;
}

function workspacePackages(root) {
    const packages = workspaceDirs(root).map(dir => {
        const { version } = JSON.parse(readFileSync(join(root, dir, 'package.json'), 'utf8'));
        return { name: dir, version };
    });
    return [...packages.filter(p => p.name === CORE), ...packages.filter(p => p.name !== CORE)];
}

function tagFor(name, version) {
    return name === CORE ? version : `${name}-v${version}`;
}

function parseTag(tag, packages) {
    const bare = BARE_TAG.exec(tag);
    if (bare) {
        const core = packages.find(p => p.name === CORE);
        if (core) return { name: core.name, version: bare[1], tag };
    }
    for (const pkg of packages) {
        if (pkg.name === CORE) continue;
        const prefix = `${pkg.name}-v`;
        if (tag.startsWith(prefix) && BARE_TAG.test(tag.slice(prefix.length))) {
            return { name: pkg.name, version: tag.slice(prefix.length), tag };
        }
    }
    throw new Error(`Unknown release tag: ${tag}`);
}

function changedPackages(packages, previousVersionOf) {
    return packages
        .filter(pkg => pkg.version !== previousVersionOf(pkg.name))
        .map(pkg => ({ ...pkg, tag: tagFor(pkg.name, pkg.version) }));
}

function releaseCommitMessage(changed) {
    return `chore: release ${changed.map(pkg => pkg.tag).join(', ')} [version bump]`;
}

function releasedTags(message) {
    const match = RELEASE_COMMIT.exec(message);
    return match === null ? null : match[1].split(', ');
}

function commitReleasesTag(message, tag) {
    return releasedTags(message)?.includes(tag) ?? false;
}

function requiredCoreVersion(message) {
    const tags = releasedTags(message);
    if (tags === null) throw new Error(`Not a release commit: ${message}`);
    return tags.find(tag => BARE_TAG.test(tag));
}

function pubDevHasVersion(json, version) {
    let versions;
    try {
        versions = JSON.parse(json)?.versions;
    } catch {}
    if (!Array.isArray(versions)) throw new Error('Malformed pub.dev package response: no versions list');
    return versions.some(v => v && v.version === version && !v.retracted);
}

function missingTagTriggers(workflowText, packages) {
    return packages
        .filter(pkg => pkg.name !== CORE)
        .filter(pkg => !workflowText.includes(`'${pkg.name}-v[0-9]+.[0-9]+.[0-9]+*'`))
        .map(pkg => pkg.name);
}

function versionAtHead(root, name) {
    try {
        const json = execFileSync('git', ['show', `HEAD:${name}/package.json`], {
            cwd: root,
            encoding: 'utf8',
            stdio: ['ignore', 'pipe', 'pipe'],
        });
        return JSON.parse(json).version;
    } catch (error) {
        if (/does not exist in|exists on disk, but not in/.test(String(error.stderr))) return undefined;
        throw error;
    }
}

function changedReport(root) {
    const changed = changedPackages(workspacePackages(root), name => versionAtHead(root, name));
    return {
        packages: changed.map(({ name, version, tag }) => ({ name, version, tag })),
        tags: changed.map(pkg => pkg.tag).join(' '),
        commitMessage: releaseCommitMessage(changed),
        summary: changed.map(pkg => `${pkg.name}@${pkg.version}`).join(', '),
        names: changed.map(pkg => pkg.name).join(','),
        versions: changed.map(pkg => pkg.version).join(','),
    };
}

function missingTags(root, ref) {
    const git = (...args) => execFileSync('git', args, { cwd: root, encoding: 'utf8', maxBuffer: 1 << 26 }).split('\n');
    for (const line of git('log', '--format=%H %s', `${ref}..HEAD`)) {
        const [commit] = line.split(' ', 1);
        const released = releasedTags(line.slice(commit.length + 1));
        if (released === null) continue;
        const packages = workspacePackages(root);
        const existing = new Set(git('tag', '--list'));
        const missing = released.map(tag => parseTag(tag, packages).tag).filter(tag => !existing.has(tag));
        if (missing.length) return { commit, tags: missing.join(' ') };
        break;
    }
    return { commit: '', tags: '' };
}

function outputLines(fields) {
    return Object.entries(fields)
        .map(([key, value]) => `${key === 'commitMessage' ? 'commit-message' : key}=${value}`)
        .join('\n');
}

function main(argv) {
    const root = resolve(__dirname, '..');
    const [command, ...args] = argv;
    switch (command) {
        case 'list': {
            const packages = workspacePackages(root).filter(p => !(args.includes('--exclude-core') && p.name === CORE));
            if (packages.length) console.log(packages.map(p => p.name).join('\n'));
            return 0;
        }
        case 'changed': {
            const report = changedReport(root);
            if (!report.packages.length) {
                console.error('No package version changed. Remove pending changesets that bump no package.');
                return 1;
            }
            console.log(outputLines({ ...report, packages: JSON.stringify(report.packages) }));
            return 0;
        }
        // Prints the tags that the newest release commit after <ref> still needs. Both outputs are empty if there are none.
        case 'missing-tags': {
            if (!args[0]) throw new Error('Usage: missing-tags <ref>');
            console.log(outputLines(missingTags(root, args[0])));
            return 0;
        }
        case 'resolve-tag': {
            if (!args[0]) throw new Error('Usage: resolve-tag <tag>');
            console.log(outputLines(parseTag(args[0], workspacePackages(root))));
            return 0;
        }
        case 'check-commit': {
            const [tag, ...subject] = args;
            if (!tag) throw new Error('Usage: check-commit <tag> <commit subject>');
            if (commitReleasesTag(subject.join(' '), tag)) return 0;
            console.error(`Expected a commit subject of the form: chore: release ${tag} [version bump] (other tags may be listed, separated by ", ")`);
            return 1;
        }
        case 'required-core-version': {
            if (!args.length) throw new Error('Usage: required-core-version <commit subject>');
            const version = requiredCoreVersion(args.join(' '));
            if (version) console.log(version);
            return 0;
        }
        case 'pub-dev-has-version': {
            if (!args[0]) throw new Error('Usage: pub-dev-has-version <version> < package.json');
            return pubDevHasVersion(readFileSync(0, 'utf8'), args[0]) ? 0 : 1;
        }
        default:
            throw new Error('Usage: release-packages.cjs <list [--exclude-core]|changed|missing-tags <ref>|resolve-tag <tag>|check-commit <tag> <subject>|required-core-version <subject>|pub-dev-has-version <version>>');
    }
}

if (require.main === module) {
    try {
        process.exitCode = main(process.argv.slice(2));
    } catch (error) {
        console.error(error.message);
        process.exitCode = 1;
    }
}

module.exports = {
    workspacePackages,
    changedReport,
    tagFor,
    parseTag,
    changedPackages,
    releaseCommitMessage,
    commitReleasesTag,
    requiredCoreVersion,
    pubDevHasVersion,
    missingTagTriggers,
};
