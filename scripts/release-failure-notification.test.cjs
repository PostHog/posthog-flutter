const test = require('node:test');
const assert = require('node:assert/strict');
const releaseFailureNotification = require('./release-failure-notification.cjs');

const context = (run) => ({
    repo: { owner: 'PostHog', repo: 'posthog-flutter' },
    payload: { workflow_run: { id: 1, run_attempt: 1, html_url: 'https://example.test/run/1', ...run } },
});

const github = (jobs) => ({
    rest: { actions: { listJobsForWorkflowRunAttempt: 'listJobs' } },
    paginate: async () => jobs,
});

const job = (name, conclusion, steps = []) => ({ name, conclusion, html_url: `https://example.test/job/${name}`, steps });

const notify = (run, jobs) =>
    releaseFailureNotification({ github: github(jobs), context: context(run), channel: 'C1', threadDirectory: undefined });

test('publish failure names the prefixed package tag', async () => {
    const payload = await notify(
        { name: 'Publish to pub.dev', head_branch: 'posthog_dio-v0.1.0', conclusion: 'failure' },
        [job('Publish to pub.dev', 'failure')],
    );
    assert.match(payload.text, /❌ Publish to pub\.dev workflow failed or was cancelled/);
    assert.match(payload.text, /\(tag `posthog_dio-v0\.1\.0`, attempt 1\)/);
});

test('core publish failure keeps the base text without a tag', async () => {
    const payload = await notify(
        { name: 'Publish to pub.dev', head_branch: '6.1.2', conclusion: 'failure' },
        [job('Publish to pub.dev', 'failure')],
    );
    assert.equal(
        payload.text,
        [
            '❌ Publish to pub.dev workflow failed or was cancelled for `PostHog/posthog-flutter` (attempt 1).',
            '• <https://example.test/job/Publish to pub.dev|Publish to pub.dev>: failure',
            '<https://example.test/run/1|View release logs> (run: failure)',
        ].join('\n'),
    );
});

test('successful publish run sends nothing', async () => {
    const payload = await notify(
        { name: 'Publish to pub.dev', head_branch: 'posthog_http-v0.1.0', conclusion: 'success' },
        [
            job('Publish to pub.dev', 'success', [{ name: 'Publish to pub.dev', conclusion: 'success' }]),
            job('Notify Slack - Released', 'success', [{ name: 'Notify Slack - Released', conclusion: 'success' }]),
        ],
    );
    assert.equal(payload, null);
});

test('skipped publish of a new package sends nothing', async () => {
    const payload = await notify(
        { name: 'Publish to pub.dev', head_branch: 'posthog_dio-v0.1.0', conclusion: 'success' },
        [
            job('Publish to pub.dev', 'success', [{ name: 'Publish to pub.dev', conclusion: 'skipped' }]),
            job('Notify Slack - Released', 'success', [{ name: 'Notify Slack - Released', conclusion: 'skipped' }]),
        ],
    );
    assert.equal(payload, null);
});

test('release failure text keeps its shape and has no tag', async () => {
    const payload = await notify(
        { name: 'Release', head_branch: 'main', conclusion: 'failure' },
        [job('Bump version, commit, and tag', 'failure', [{ name: 'x', conclusion: 'failure' }])],
    );
    assert.equal(
        payload.text,
        [
            '❌ Release workflow failed or was cancelled for `PostHog/posthog-flutter` (attempt 1).',
            '• <https://example.test/job/Bump version, commit, and tag|Bump version, commit, and tag>: failure',
            '<https://example.test/run/1|View release logs> (run: failure)',
        ].join('\n'),
    );
});
