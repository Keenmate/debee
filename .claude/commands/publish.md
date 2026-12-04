---
description: Release debee — version, CHANGELOG, release notes, checks, commit, tag and push (the tag triggers the GitHub release)
argument-hint: "[patch|minor|major|X.Y.Z]  (empty = ship the version already in the scripts)"
---

# /publish — release debee

Prepare and publish a debee release: **$ARGUMENTS**

Invoking this command is the go-ahead to commit, tag and push. Pushing the tag `vX.Y.Z` starts
`.github/workflows/release.yml`, which reruns the release check, builds `debee-X.Y.Z.zip` +
`.sha256` and publishes the GitHub release with `release-notes/X.Y.Z.md` as its text. A tag
cannot be taken back quietly once pushed, so **stop at the first failed gate** and report; never
skip a check to get through.

## Where things live

- **Version:** in all three orchestrators, always identical:
  `postgresql/debee.py` `__version__ = "X.Y.Z"`, `postgresql/debee.sh` `DEBEE_VERSION="X.Y.Z"`,
  `postgresql/debee.ps1` `$DebeeVersion = "X.Y.Z"`.
- **CHANGELOG:** `postgresql/CHANGELOG.md`, Keep a Changelog, `## [X.Y.Z] - YYYY-MM-DD`. No
  `[Unreleased]` section and no `[PUBLISHED]` marker: **a version is released when its tag `vX.Y.Z`
  exists.** Versions that never got a tag (1.1.0–1.2.0) are folded into the next release.
- **Release notes:** `release-notes/X.Y.Z.md`, the upgrade guide. Template and rules:
  `.github/release-notes-template.md` (adapted from the BlissFramework rulebook
  `C:\Git\BlissFramework\guidelines\web-components\release-notes.md`). Example: `release-notes/1.3.0.md`.
- **Checks:** `.github/scripts/check-release.sh X.Y.Z` (versions, CHANGELOG section, notes shape,
  scripts start) and the scenario harness in `../debee-database` (`python check.py`).
- **Branch:** `prod` (pushed to `origin`).

## 1. Resolve versions

- `LAST_TAG` = the highest `vX.Y.Z` tag (`git tag --list 'v*' --sort=-v:refname | head -1`), after
  `git fetch --tags origin`. `BASELINE` = `LAST_TAG` without the `v`.
- `CURRENT` = the version in `debee.py`. If the three scripts disagree, stop and list them.
- `NEW_VERSION` from the argument:

| Argument | NEW_VERSION |
|---|---|
| empty | `CURRENT` (the usual case: the version was bumped while developing). If `vCURRENT` is already tagged, stop: there is nothing unreleased; ask whether they meant `patch` / `minor` / `major`. |
| `patch` / `minor` / `major` | SemVer bump of `BASELINE` (strip any `-suffix` first). If `CURRENT` is already above `BASELINE` and differs from the result, stop and ask which one is meant. |
| `X.Y.Z` (or `X.Y.Z-rcN`) | exactly that. It must be greater than `BASELINE`. |

Anything else: stop and ask. Tell the user `BASELINE → NEW_VERSION` before changing files.

## 2. Sanity checks

- Branch is `prod`; `git fetch origin` and `prod` is not behind `origin/prod` (ahead is fine, those
  commits ship with the release).
- Tag `vNEW_VERSION` exists neither locally nor on `origin` (`git ls-remote --tags origin vNEW_VERSION`).
- `git status`: uncommitted changes other than files this command edits (scripts' version lines,
  CHANGELOG, release notes, README / docs) → list them and ask whether they belong to this release.
  Never commit `.debee*.env` or `__pycache__/`.

## 3. Version and CHANGELOG

- If `NEW_VERSION` ≠ `CURRENT`, set it in all three scripts (only the version line; keep `debee.ps1`'s
  BOM, LF line endings and tabs).
- The CHANGELOG must have a section for `NEW_VERSION`:
  - Missing, but there is a topmost untagged section for another version (e.g. `1.4.0` when
    releasing `2.0.0`): rename that heading.
  - Missing entirely: stop. Entries are written while developing, not invented here.
  - Set its date to today (`## [NEW_VERSION] - YYYY-MM-DD`). Leave the bullets alone.
- Compare the CHANGELOG with the work since `LAST_TAG`: `git log --oneline LAST_TAG..HEAD` plus any
  uncommitted changes. Every substantive commit (behaviour, CLI, test runner, docs a user reads) must
  be covered by the sections between `BASELINE` and `NEW_VERSION`. Something missing: show it and ask;
  don't write entries on the user's behalf.

## 4. Release notes

Required for every minor, major and pre-release, and for a patch whose CHANGELOG sections have an
Added / Changed / Removed / Security entry. A patch with only Fixed / Internal entries may skip them
(ask); its release text is then the CHANGELOG section.

**Missing → draft, show, get approval:**
- Baseline = `BASELINE` (the last tag). Cover every CHANGELOG section after it, and say which
  untagged versions are folded in.
- Follow the template exactly: title `# Debee NEW_VERSION — Release Notes`, status line
  (`**Stable**`, or `**Pre-release**` for a `-` version) with the download link, baseline paragraph,
  theme paragraph, absolute CHANGELOG link → Contents → Requirements → Upgrade checklist → Breaking
  changes → Behaviour changes → New features → Visible changes without a migration → Fixes →
  Documentation → Internal. Drop empty sections except Requirements and Upgrade checklist.
- Every Removed / breaking Changed entry gets a Breaking-changes `###` **and** a checklist item; every
  behaviour change that can bite (exit codes, defaults, what counts as a failure, CLI syntax) gets a
  checklist item. Audiences that fit debee: Everyone, CI jobs and Makefiles, Migration authors, Test
  authors, debee.ps1 / debee.sh users.
- Requirements: PostgreSQL server, `psql` / `pg_restore`, Python for `debee.py`, Bash (+ Python 3)
  for `debee.sh`, PowerShell for `debee.ps1`. Mark what moved since the baseline.
- Show the draft as markdown and ask: (a) write as-is, (b) edit, (c) abort. Write the file only on
  approval.

**Present → validate:** status-line date = the CHANGELOG date, baseline = `BASELINE`, every breaking
or behaviour change of the covered CHANGELOG sections is in the checklist. Fix small drift (date,
a missing item) and mention it; ask before rewriting a section.

When the notes change something user-visible in the docs (requirements, CLI syntax), the
`postgresql/README.md`, `postgresql/docs/*.md` and `ai/*.txt` must say the same.

## 5. Checks — all must pass

1. `bash .github/scripts/check-release.sh NEW_VERSION`
2. `python ../debee-database/check.py parity`
3. `python ../debee-database/check.py` — every scenario × py / sh / ps1. Needs the database from
   `../debee-database/.debee.env`; if it is not reachable, stop and ask the user to start it (don't
   release without the scenario run). Any `FAIL` or `XPASS` stops the release. A `SKIP` is fine only
   for steps limited by `since` / `until`.

## 6. Commit, tag, push

- Stage the files changed for the release (version lines, CHANGELOG, `release-notes/NEW_VERSION.md`,
  docs) plus the changes the user confirmed in step 2. Commit:

  ```
  vNEW_VERSION - <one-line headline of the release>

  <3–8 bullets paraphrased from the CHANGELOG, grouped Added / Changed / Fixed>

  Co-Authored-By: ...   (the attribution line from the session instructions)
  ```

  If only the date / notes changed and the code was committed earlier, the subject is still
  `vNEW_VERSION - release notes and date`.
- Annotated tag on that commit: `git tag -a vNEW_VERSION -m "debee NEW_VERSION"`.
- Push the branch first, then the tag: `git push origin prod`, then `git push origin vNEW_VERSION`.
  If the branch push is rejected, stop; do not push the tag.
- `../debee-database`: if its branch is ahead of its remote, those scenarios test this release;
  push it too (`git -C ../debee-database push`). Uncommitted changes there: ask.

## 7. Report

- `BASELINE → NEW_VERSION`, the commit and tag, what was pushed (both repos).
- Release notes: written / validated, with anything that was fixed.
- Check results (scenario totals: PASS / SKIP / FAIL).
- Where to watch the build: `https://github.com/KeenMate/debee/actions` and, once done,
  `https://github.com/KeenMate/debee/releases/tag/vNEW_VERSION`. (`gh` is not installed here, so
  the workflow result is not checked from this session.)
- If the workflow fails after the push, the fix is a new commit and `git push origin prod`; move the
  tag only after asking (`git tag -f`, `git push -f origin vNEW_VERSION`), and never once the release
  has been downloaded.
