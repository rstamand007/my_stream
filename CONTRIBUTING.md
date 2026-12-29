# Contributing & Git Flow Guide

This repository follows **Git Flow** with two permanent branches:

- **`main`** — production releases only, tagged as `v<major>.<minor>.<patch>`.
- **`develop`** — integration branch (default branch on GitHub).

## Branch Types & Merge Rules

| Type | Branch from | Merge into | Merge strategy | Naming |
|---|---|---|---|---|
| Feature | `develop` | `develop` | Squash or merge commit | `feature/<short-name>` |
| Release | `develop` | `main` **and** `develop` | **Merge commit (`--no-ff`) only** | `release/<major>.<minor>.<patch>` |
| Hotfix | `main` | `main` **and** `develop` | **Merge commit (`--no-ff`) only** | `hotfix/<major>.<minor>.<patch>` |

> **Important:** Never squash-merge or rebase-merge `develop`, `release/*`, or `hotfix/*` into `main`. Doing so breaks shared commit history and causes false merge conflicts on future releases.

## Day-to-Day Workflows

### 1. Starting a feature
```bash
git checkout develop
git pull origin develop
git checkout -b feature/<short-name>
# ... commit changes ...
git push -u origin feature/<short-name>
```
Open a Pull Request targeting **`develop`**.

### 2. Cutting a release
```bash
git checkout develop
git pull origin develop
git checkout -b release/<x.y.z>
# Bump `version: x.y.z+<build>` in pubspec.yaml and commit
git push -u origin release/<x.y.z>
```
1. Open a PR `release/<x.y.z>` → **`main`** and merge using a **merge commit**.
2. Tag the merge commit on `main` as `v<x.y.z>` and push the tag.
3. Open a back-merge PR **`main` → `develop`** and merge using a **merge commit** (so `develop` gets the version bump and any release fixes).

### 3. Hotfix on production
```bash
git checkout main
git pull origin main
git checkout -b hotfix/<x.y.z>
# Fix bug, bump version in pubspec.yaml, commit
git push -u origin hotfix/<x.y.z>
```
1. Open a PR `hotfix/<x.y.z>` → **`main`** and merge using a **merge commit**.
2. Tag the merge commit on `main` as `v<x.y.z>`.
3. Open a back-merge PR **`main` → `develop`** and merge using a **merge commit**.

## Local Verification
Before opening a PR, run:
```bash
flutter analyze
flutter test
```
