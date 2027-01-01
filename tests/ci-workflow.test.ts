// CI contract tests run in Node and intentionally inspect the committed workflow file.
import { execFileSync } from 'node:child_process';
import { readdirSync, readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';

const workflow = readFileSync('.github/workflows/ci.yml', 'utf8');
const harness = readFileSync('scripts/e2e-harness.sh', 'utf8');
const runner = readFileSync('scripts/run-e2e.sh', 'utf8');
const vitestE2eConfig = readFileSync('vitest.e2e.config.ts', 'utf8');
const eslintConfig = readFileSync('eslint.config.mts', 'utf8');
const syncManagerE2eSuite = readFileSync('e2e-tests/provider/suites/sync-manager.e2e.test.ts', 'utf8');

describe('CI workflow contracts', () => {
    it('runs feature-branch CI only through its pull request workflow', () => {
        const pushTriggerStart = workflow.indexOf('  push:');
        const pullRequestTriggerStart = workflow.indexOf('  pull_request:', pushTriggerStart);
        const pushTrigger = workflow.slice(pushTriggerStart, pullRequestTriggerStart);

        expect(pushTrigger).toContain('branches: [main, master]');
        expect(pushTrigger).not.toContain("'**'");
    });

    it('keeps whole-suite retries on the GitHub leg only', () => {
        const stepStart = workflow.indexOf('- name: Run provider E2E (production TypeScript, real provider)');
        const stepEnd = workflow.indexOf('- name: Run GitLab E2E', stepStart);
        const retryStep = workflow.slice(stepStart, stepEnd);
        expect(retryStep).toContain("matrix.provider == 'github'");
        expect(retryStep).toContain('max_attempts: 3');
        expect(retryStep).toContain('retry_wait_seconds: 15');
    });

    it('runs GitLab E2E once and relies on bounded request-level retries', () => {
        const stepStart = workflow.indexOf('- name: Run GitLab E2E');
        const stepEnd = workflow.indexOf('- name: Cleanup', stepStart);
        const gitlabStep = workflow.slice(stepStart, stepEnd);
        expect(gitlabStep).toContain("matrix.provider == 'gitlab'");
        expect(gitlabStep).toContain('timeout-minutes: 15');
        expect(gitlabStep).toContain('run: scripts/run-e2e.sh --provider gitlab');
        expect(gitlabStep).not.toContain('nick-fields/retry');
    });

    it('runs secretless Gitea E2E on an ephemeral GitHub-hosted runner', () => {
        expect(workflow).toMatch(/gitea-e2e:[\s\S]*?runs-on: ubuntu-latest/);
        expect(workflow).toMatch(/gitea-e2e:[\s\S]*?permissions:\n\s+contents: read/);
        expect(workflow).toContain('scripts/run-e2e.sh --provider gitea');
        expect(workflow).not.toContain('Gitea E2E is disabled in CI');
    });

    it('keeps credentialed providers on self-hosted runners away from fork and Dependabot PRs', () => {
        const providerStart = workflow.indexOf('  provider-e2e:');
        const finalGateStart = workflow.indexOf('  # ── Final gate', providerStart);
        const providerJob = workflow.slice(providerStart, finalGateStart);
        const giteaStart = workflow.indexOf('  gitea-e2e:');
        const lintStart = workflow.indexOf('  lint:', giteaStart);
        const giteaJob = workflow.slice(giteaStart, lintStart);

        expect(providerJob).toContain('provider: github');
        expect(providerJob).toContain("shard: '1/2'");
        expect(providerJob).toContain("shard: '2/2'");
        expect(providerJob).toContain('provider: gitlab');
        expect(providerJob).toContain('max-parallel: 3');
        expect(providerJob).toContain("github.event_name != 'pull_request'");
        expect(providerJob).toContain('github.event.pull_request.head.repo.full_name == github.repository');
        expect(providerJob).toContain("github.actor != 'dependabot[bot]'");
        expect(providerJob).toContain("github.event.pull_request.user.login != 'dependabot[bot]'");

        // Secretless Gitea E2E and fast checks remain enabled on Dependabot PRs.
        expect(giteaJob).not.toContain('dependabot[bot]');
    });

    it('applies the e2e-relevant path filter on main pushes while keeping schedule and workflow_dispatch unconditional', () => {
        const giteaStart = workflow.indexOf('  gitea-e2e:');
        const lintStart = workflow.indexOf('  lint:', giteaStart);
        const giteaJob = workflow.slice(giteaStart, lintStart);

        const providerStart = workflow.indexOf('  provider-e2e:');
        const finalGateStart = workflow.indexOf('  # ── Final gate', providerStart);
        const providerJob = workflow.slice(providerStart, finalGateStart);

        for (const job of [giteaJob, providerJob]) {
            expect(job).toContain("needs.changes.outputs.e2e-relevant == 'true'");
            expect(job).toContain("github.event_name == 'schedule'");
            expect(job).toContain("github.event_name == 'workflow_dispatch'");
            expect(job).not.toContain("github.ref == 'refs/heads/main'");
        }
    });

    it('runs pnpm run build only once in the build job and reuses its artifact in package', () => {
        const unitTestStart = workflow.indexOf('  unit-test:');
        const buildStart = workflow.indexOf('  build:', unitTestStart);
        const integrationStart = workflow.indexOf('  # ── Integration check:', buildStart);
        const packageStart = workflow.indexOf('  package:');
        const releaseMetadataStart = workflow.indexOf('  release-metadata:', packageStart);

        const unitTestJob = workflow.slice(unitTestStart, buildStart);
        const buildJob = workflow.slice(buildStart, integrationStart);
        const packageJob = workflow.slice(packageStart, releaseMetadataStart);

        expect(unitTestJob).not.toContain('pnpm run build');
        expect(buildJob).toContain('pnpm run build');
        expect(buildJob).toContain('artifact-name: ${{ steps.artifact.outputs.name }}');
        expect(packageJob).not.toContain('pnpm run build');
        expect(packageJob).toContain('actions/download-artifact@');
        expect(packageJob).toContain('name: ${{ needs.build.outputs.artifact-name }}');
    });

    it('isolates parallel GitHub E2E shards across concurrency, workdirs, pnpm stores, and branch namespaces', () => {
        const providerStart = workflow.indexOf('  provider-e2e:');
        const finalGateStart = workflow.indexOf('  # ── Final gate', providerStart);
        const providerJob = workflow.slice(providerStart, finalGateStart);

        expect(providerJob).toContain("format('provider-e2e-{0}-{1}-{2}', matrix.provider, matrix.shard_id, github.run_id)");
        expect(providerJob).toContain('/${{ matrix.provider }}/${{ matrix.shard_id }}');
        expect(providerJob).toContain('pnpm-store-${{ matrix.provider }}-${{ matrix.shard_id }}');
        expect(providerJob).toContain('--shard "${{ matrix.shard }}"');

        const output = execFileSync(
            'bash',
            [
                '-c',
                [
                    'source scripts/e2e-namespace.sh',
                    'echo "PR_PREFIX=$(e2e_pr_prefix 173)"',
                    'echo "PR_S1=$(e2e_test_branch github 999 1 173 \'\' \'1/2\')"',
                    'echo "PR_S2=$(e2e_test_branch github 999 1 173 \'\' \'2/2\')"',
                    'echo "PR_GL=$(e2e_test_branch gitlab 999 1 173 \'\' \'\')"',
                    'echo "BR_PREFIX=$(e2e_branch_prefix main)"',
                    'echo "BR_S1=$(e2e_test_branch github 999 1 \'\' main \'1/2\')"',
                    'echo "BR_S2=$(e2e_test_branch github 999 1 \'\' main \'2/2\')"',
                ].join(' && '),
            ],
            { encoding: 'utf8' },
        );
        const env = new Map<string, string>(
            output.trim().split('\n').map((line) => {
                const idx = line.indexOf('=');
                return [line.slice(0, idx), line.slice(idx + 1)] as const;
            }),
        );
        const get = (key: string): string => env.get(key) ?? '';

        const prPrefix = get('PR_PREFIX');
        const prS1 = get('PR_S1');
        const prS2 = get('PR_S2');
        const prGl = get('PR_GL');
        const brPrefix = get('BR_PREFIX');
        const brS1 = get('BR_S1');
        const brS2 = get('BR_S2');

        expect(prS1).toBe('e2e/pr/173/github/run-999-1-shard-1-2');
        expect(prS2).toBe('e2e/pr/173/github/run-999-1-shard-2-2');
        expect(prGl).toBe('e2e/pr/173/gitlab/run-999-1');
        expect(prS1).not.toBe(prS2);
        expect(prPrefix).toBe('e2e/pr/173/');
        expect(prS1.startsWith(prPrefix)).toBe(true);
        expect(prS2.startsWith(prPrefix)).toBe(true);
        expect(brPrefix).toMatch(/^e2e\/branch\/main-[0-9a-f]{8}\/$/);
        expect(brS1).not.toBe(brS2);
        expect(brS1.startsWith(brPrefix)).toBe(true);
        expect(brS2.startsWith(brPrefix)).toBe(true);
    });

    it('partitions E2E suites cleanly across shards without dropping or duplicating suites', () => {
        const listSuites = (extraArgs: string[]): string[] =>
            execFileSync('bash', ['scripts/run-e2e.sh', '--provider', 'github', '--list-suites', ...extraArgs], {
                encoding: 'utf8',
            })
                .trim()
                .split('\n')
                .filter(Boolean);

        const allSuites = listSuites([]);
        const shard1 = listSuites(['--shard', '1/2']);
        const shard2 = listSuites(['--shard', '2/2']);

        expect(allSuites.length).toBeGreaterThanOrEqual(5);
        expect(shard1.length).toBeGreaterThan(0);
        expect(shard2.length).toBeGreaterThan(0);
        expect(shard1.filter((suite) => shard2.includes(suite))).toEqual([]);
        expect([...shard1, ...shard2].sort()).toEqual([...allSuites].sort());

        for (const invalidShard of ['0/2', '3/2', 'invalid']) {
            expect(() =>
                execFileSync('bash', ['scripts/run-e2e.sh', '--provider', 'github', '--list-suites', '--shard', invalidShard], {
                    stdio: 'pipe',
                }),
            ).toThrow();
        }
    });

    it('allocates an isolated concurrency identity to manual and scheduled runs', () => {
        const independentRunIdentity = "format('{0}-{1}', github.event_name, github.run_id)";
        expect(workflow.split(independentRunIdentity)).toHaveLength(2);
    });

    it('keeps PR update cancellation whole and queues GitLab jobs across workflows', () => {
        // A newer pull_request run supersedes the older whole DAG for that
        // branch. GitLab's separate job group only serializes its API-heavy
        // leg and queues rather than cancelling another run.
        expect(workflow).toMatch(/^concurrency:\n/m);
        expect(workflow).toContain('&& (github.head_ref || github.ref_name)');
        expect(workflow).toContain('cancel-in-progress: true');
        expect(workflow.match(/group: >-\n\s+ci-\$\{\{/)).toBeTruthy();
        const providerJobStart = workflow.indexOf('  provider-e2e:');
        const providerJobEnd = workflow.indexOf('  # ── Final gate', providerJobStart);
        const providerJob = workflow.slice(providerJobStart, providerJobEnd);
        expect(providerJob).toMatch(/concurrency:\n\s+group: >-\n\s+\$\{\{ matrix\.provider == 'gitlab'/);
        expect(providerJob).toContain("format('gitlab-e2e-{0}', github.repository)");
        expect(providerJob).toContain('queue: max');
    });

    it('does not let workflow_dispatch or schedule cancel branch CI', () => {
        // Manual/scheduled runs get unique groups (event_name + run_id), so
        // they can neither cancel nor be cancelled by branch CI runs.
        const concurrencyBlock = workflow.slice(workflow.indexOf('concurrency:'), workflow.indexOf('jobs:'));
        expect(concurrencyBlock).toContain("github.event_name == 'push' || github.event_name == 'pull_request'");
        expect(concurrencyBlock).toContain("format('{0}-{1}', github.event_name, github.run_id)");
        expect(concurrencyBlock).not.toContain('workflow_dispatch');
        expect(concurrencyBlock).not.toContain('schedule');
    });

    it('runs lint, unit-test, build, and provider-e2e in parallel (no validation waits on E2E)', () => {
        // The old preflight -> provider-e2e -> e2e-gate -> reusable-CI serial
        // chain is gone; every validation job starts right after the push.
        expect(workflow).not.toContain('preflight:');
        expect(workflow).not.toContain('e2e-gate:');
        expect(workflow).not.toContain('needs: [changes, preflight]');
        expect(workflow).not.toContain('needs: e2e-gate');
    });

    it('gates release on live validation runs and skips superseded run duplicates', () => {
        expect(workflow).toContain('name: CI / Required Checks');
        expect(workflow).toContain('needs: [lint, unit-test, build, gitea-e2e, provider-e2e]');
        expect(workflow).toContain('if: always() && !cancelled()');
        // A cancelled whole workflow is superseded by the winning DAG. Live
        // failures still flow through the aggregate and block downstream jobs.
        expect(workflow).toContain('needs: [required-checks]');
        expect(workflow).not.toContain('run-ci=false');
        expect(workflow).not.toContain('needs.e2e-gate.outputs.run-ci');
    });

    it('passes required-checks when provider-e2e is skipped while failing on core check skips or failures', () => {
        const requiredStart = workflow.indexOf('  required-checks:');
        const releaseStart = workflow.indexOf('  # ── Release', requiredStart);
        const requiredJob = workflow.slice(requiredStart, releaseStart);

        const runMatch = requiredJob.match(/run:\s*\|\n([\s\S]+)$/);
        const scriptBlock = runMatch?.[1];
        expect(scriptBlock).toBeDefined();
        const script = (scriptBlock ?? '').replace(/^ {10}/gm, '');

        const runAggregate = (envOverrides: Record<string, string>): number => {
            try {
                execFileSync('bash', ['-c', script], {
                    env: {
                        PATH: process.env.PATH ?? '',
                        RESULT_LINT: 'success',
                        RESULT_UNIT_TEST: 'success',
                        RESULT_BUILD: 'success',
                        RESULT_GITEA_E2E: 'success',
                        RESULT_PROVIDER_E2E: 'success',
                        ...envOverrides,
                    },
                    stdio: 'pipe',
                });
                return 0;
            } catch (err) {
                return (err as { status?: number }).status ?? 1;
            }
        };

        expect(runAggregate({})).toBe(0);
        expect(runAggregate({ RESULT_PROVIDER_E2E: 'skipped' })).toBe(0);
        expect(runAggregate({ RESULT_GITEA_E2E: 'skipped', RESULT_PROVIDER_E2E: 'skipped' })).toBe(0);
        expect(runAggregate({ RESULT_PROVIDER_E2E: 'failure' })).toBe(1);
        expect(runAggregate({ RESULT_PROVIDER_E2E: 'cancelled' })).toBe(1);
        expect(runAggregate({ RESULT_GITEA_E2E: 'failure' })).toBe(1);
        expect(runAggregate({ RESULT_LINT: 'skipped' })).toBe(1);
        expect(runAggregate({ RESULT_UNIT_TEST: 'failure' })).toBe(1);
        expect(runAggregate({ RESULT_BUILD: 'skipped' })).toBe(1);
    });
});

describe('local Gitea harness contracts', () => {
    it('publishes Gitea on a Docker-assigned localhost port', () => {
        expect(harness).toContain('-p 127.0.0.1::3000');
        expect(harness).toContain('docker port "$name" 3000/tcp');
        expect(harness).toContain('local base_url="http://127.0.0.1:${host_port}"');
        expect(harness).not.toContain("docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}'");
    });

    it('allocates an isolated default workdir for concurrent local runs', () => {
        expect(runner).toContain('mktemp -d "${TMPDIR:-/tmp}/gfs-e2e-${provider}.XXXXXX"');
        expect(runner).toContain('created_workdir=1');
    });
});

describe('E2E scanner-boundary contracts (e2e-tests/provider, no runtime generation)', () => {
    it('triggers E2E on the e2e-tests/** boundary, not the old e2e/** path', () => {
        expect(workflow).toContain("- 'e2e-tests/**'");
        expect(workflow).not.toContain("- 'e2e/**'");
    });

    it('triggers E2E when the suite manifest or the E2E vitest config changes', () => {
        expect(workflow).toContain("- 'scripts/e2e-suites.txt'");
        expect(workflow).toContain("- 'vitest.e2e.config.ts'");
    });

    it('triggers E2E on the real sync/ and source-control/ logic directories, not just the sync-manager.ts compat shim', () => {
        expect(workflow).toContain("- 'src/logic/sync/**'");
        expect(workflow).toContain("- 'src/logic/source-control/**'");
    });

    it('runs suites from e2e-tests/provider/suites, not the old e2e/suites path', () => {
        expect(runner).toContain('e2e-tests/provider/suites');
        expect(runner).not.toContain('e2e/suites');
    });

    it('does not generate scanner-workaround runtime adapters at provision time', () => {
        expect(harness).not.toContain('generate_runtime');
        expect(harness).not.toContain('E2E_RUNTIME_DIR');
        expect(harness).not.toMatch(/runtime_dir/);
    });

    it('points vitest.e2e.config.ts at committed static runtime files, not an E2E_RUNTIME_DIR alias', () => {
        expect(vitestE2eConfig).not.toContain('E2E_RUNTIME_DIR');
        expect(vitestE2eConfig).not.toContain('@e2e-runtime');
        expect(vitestE2eConfig).toContain('./e2e-tests/provider/runtime/obsidian-request-url.ts');
        expect(vitestE2eConfig).toContain('./e2e-tests/provider/runtime/window-timers.ts');
        expect(vitestE2eConfig).toContain("include: ['e2e-tests/provider/suites/**/*.e2e.test.ts']");
    });

    it('scopes e2e-tests/** Node-tooling lint exemptions to that directory, not the whole repo', () => {
        expect(eslintConfig).toContain('"e2e-tests/**/*.ts"');
        expect(eslintConfig).not.toContain('"e2e/**/*.ts"');
    });

    it('still blocks src/ imports of the removed legacy sync-status presentation layer', () => {
        // Architecture regression guard for the SyncStatusView -> Source
        // Control migration (see docs/source-control.md): a future refactor
        // must not silently drop this no-restricted-imports rule and let
        // ui/sync-status or SyncStatusView get re-wired back in.
        expect(eslintConfig).toContain('"**/ui/sync-status"');
        expect(eslintConfig).toContain('"**/ui/sync-status/*"');
        expect(eslintConfig).toContain('"**/SyncStatusView"');
        expect(eslintConfig).toContain('"**/ui/SyncStatusView"');
        expect(eslintConfig).toContain('no-restricted-imports');
    });

    it('exercises remote delete through the Source Control application path, not a direct provider bypass', () => {
        // The remote-delete E2E used to call `service.deleteFile()` directly,
        // reproducing what the removed SyncStatusView UI used to do. The
        // current production path is SourceControlActionService.deleteRemote()
        // -> SyncWorkspace.deleteRemote() -> RemoteDeleteExecutor ->
        // gitService.deleteFile() -- a future edit must keep exercising that
        // chain instead of quietly reverting to the raw provider call.
        expect(syncManagerE2eSuite).not.toMatch(/\bservice\.deleteFile\(/);
        expect(syncManagerE2eSuite).toContain('actionService.deleteRemote(');
        expect(syncManagerE2eSuite).toContain("from '../../../src/logic/source-control/SourceControlActionService'");
        expect(syncManagerE2eSuite).toContain("from '../../../src/logic/sync/SyncWorkspace'");
    });
});

describe('GitHub Actions supply-chain contracts', () => {
    const workflowFiles = readdirSync('.github/workflows')
        .filter((file) => file.endsWith('.yml') || file.endsWith('.yaml'))
        .sort();
    const actionsLock = readFileSync('.github/workflows/actions.lock', 'utf8');
    const dependabotConfig = readFileSync('.github/dependabot.yml', 'utf8');
    const supplyChainWorkflow = readFileSync('.github/workflows/workflow-supply-chain.yml', 'utf8');
    const releaseBuildWorkflow = readFileSync('.github/workflows/release-build.yml', 'utf8');

    it('pins all external workflow actions to major version tags backed by actions.lock', () => {
        const externalRefs = new Set<string>();
        const majorTagPattern = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+(?:\/[^\s@]+)?@v[0-9]+$/;

        for (const file of workflowFiles) {
            const relPath = `.github/workflows/${file}`;
            expect(actionsLock).toContain(`'${relPath}':`);

            const content = readFileSync(relPath, 'utf8');
            for (const match of content.matchAll(/^\s*(?:-\s*)?uses:\s*([^\s#]+)/gm)) {
                const ref = match[1];
                if (!ref || ref.includes('/.github/workflows/')) {
                    continue;
                }
                expect(ref, `${relPath} uses non-major action ref ${ref}`).toMatch(majorTagPattern);
                externalRefs.add(ref);
            }
        }

        expect(externalRefs.size).toBeGreaterThanOrEqual(7);
        for (const ref of externalRefs) {
            expect(actionsLock).toContain(`'${ref}':`);
        }
    });

    it('pins all remote reusable workflows to full 40-char commit SHAs', () => {
        const reusableRefs: Array<{ file: string; ref: string }> = [];
        const fullShaReusablePattern = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+\/\.github\/workflows\/[^\s@/]+\.ya?ml@[0-9a-f]{40}$/;

        for (const file of workflowFiles) {
            const relPath = `.github/workflows/${file}`;
            const content = readFileSync(relPath, 'utf8');
            for (const match of content.matchAll(/^\s*uses:\s*([^\s#]+)/gm)) {
                const ref = match[1];
                if (!ref || !ref.includes('/.github/workflows/')) {
                    continue;
                }
                expect(ref, `${relPath} must pin reusable workflow to a full 40-char SHA`).toMatch(fullShaReusablePattern);
                reusableRefs.push({ file, ref });
            }
        }

        expect(reusableRefs.length).toBeGreaterThanOrEqual(2);
        expect(releaseBuildWorkflow).toMatch(
            /uses:\s*firstsun-dev\/\.github\/\.github\/workflows\/obsidian-plugin-release-build\.yml@[0-9a-f]{40}/,
        );
        expect(supplyChainWorkflow).toMatch(
            /uses:\s*firstsun-dev\/\.github\/\.github\/workflows\/_workflow-supply-chain\.yml@[0-9a-f]{40}/,
        );
    });

    it('configures Dependabot weekly github-actions updates with a 7-day cooldown', () => {
        expect(dependabotConfig).toMatch(/package-ecosystem:\s*["']?github-actions["']?/);
        expect(dependabotConfig).toMatch(/interval:\s*["']?weekly["']?/);
        expect(dependabotConfig).toContain('cooldown:');
        expect(dependabotConfig).toMatch(/default-days:\s*7/);
    });

    it('keeps ci.yml workflow-level permissions least-privilege and grants pull-requests: read to changes', () => {
        const permissionsBlock = workflow.slice(workflow.indexOf('permissions:'), workflow.indexOf('\non:'));
        expect(permissionsBlock).toContain('contents: read');
        expect(permissionsBlock).not.toContain(': write');

        const changesStart = workflow.indexOf('  changes:');
        const giteaStart = workflow.indexOf('  gitea-e2e:', changesStart);
        const changesJob = workflow.slice(changesStart, giteaStart);
        expect(changesJob).toMatch(/permissions:\n\s+contents: read\n\s+pull-requests: read/);
    });
});
