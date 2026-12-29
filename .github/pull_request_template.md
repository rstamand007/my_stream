## Summary
<!-- Briefly describe what this PR changes and why. -->

## Git Flow Checklist
- [ ] Target branch is correct:
  - `feature/*` → `develop`
  - `release/*` → `main` (followed by a back-merge PR into `develop`)
  - `hotfix/*` → `main` (followed by a back-merge PR into `develop`)
- [ ] Merge strategy is correct:
  - **Merge commit (`--no-ff`)** for `release/*`, `hotfix/*`, and `main` → `develop` back-merges (never squash/rebase!)
  - Squash or merge commit for `feature/*` → `develop`
- [ ] For releases/hotfixes: `pubspec.yaml` version (`major.minor.patch+build`) is updated

## Verification
- [ ] `flutter analyze` passes
- [ ] `flutter test` passes
