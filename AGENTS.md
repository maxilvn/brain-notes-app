# Agent Notes

## iOS Simulator verification

Routine iOS Simulator verification for this repository uses the project's dedicated persistent Grok Build macOS cloud runner in the `inkwell` environment (currently `Inkwell Runner 1`). Never use Maxi's MacBook, Simlock, T3 device tools, SSH/leased-Mac paths, Docker, or ad-hoc cloud machines for routine verification.

Linux or server implementation threads must not run local Xcode/Simulator verification. After pushing the branch and opening or updating the PR, a normal implementation thread that needs verification should dispatch and evaluate it itself with the `grok-runner` helper:

```bash
grok-runner list --project inkwell
grok-runner dispatch --project inkwell --pr <number> --sha <exact-40-char-head-sha> --lane <lane> --prompt-file <file>
grok-runner wait --run-id <run-id> --timeout 3600
grok-runner artifacts --run-id <run-id> --out <unique-local-artifact-dir>
```

The prompt file must repeat the exact PR number and exact HEAD SHA and describe the requested lanes and evidence. One runner accepts only one active run. If `grok-runner` access fails, no idle project runner is available, or dispatch/wait/artifact collection fails, do not use a fallback machine or create an ad-hoc cloud agent: report verification explicitly as not run/unverified and hand the exact PR/SHA to the coordinating agent or authorized verification orchestrator. Verification results must always be reported separately from implementation.

Every verification request must name the exact PR and HEAD SHA. The runner must reset its persistent workspace clean to that SHA, use fresh exact-head builds for merge-relevant evidence, report `BUILD`, `TESTS`, `AUDITS`, and `VISUAL` separately, and never claim an unrun lane. The verification runner must not edit source files, create commits or pushes, comment on PRs, or merge. Artifacts must be stored under a unique prefix such as `artifacts/pr<number>/<sha>/`.

UI changes require light and dark simulator inspection with screenshots. After artifact download, the implementation thread must inspect the relevant screenshots itself rather than trusting a runner PASS blindly. Attach the relevant screenshots to the PR with `gh pr comment --attach`, together with the exact HEAD SHA, runner/environment, and separated verification results; local server paths alone are not PR evidence.

Physical-device behavior, signing, release/distribution, and Apple-account operations remain separate hardware/Mac tasks and must not be claimed from simulator evidence.
