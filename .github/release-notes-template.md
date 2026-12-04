# Debee {{VERSION}} — Release Notes

**Released:** {{YYYY-MM-DD}} · **Stable** (download `debee-{{VERSION}}.zip` from the [release page](https://github.com/KeenMate/debee/releases/tag/v{{VERSION}}))

These notes cover the changes since **{{BASELINE}}**, the last released version. {{Links to earlier
notes a reader may still need, e.g. "Upgrading from 1.0.x? Read the [1.3.0](1.3.0.md) notes first."}}

{{One short paragraph: what this release is about — its one to three themes. For a major: say it
is breaking and what that means for existing projects.}}

The exhaustive, per-change list is in
[`CHANGELOG.md`](https://github.com/KeenMate/debee/blob/prod/postgresql/CHANGELOG.md) (section
{{VERSION}}); this document is the upgrade guide and the highlights.

---

## Contents

1. [Requirements](#requirements)
2. [Upgrade checklist](#upgrade-checklist)
3. {{one line per ## section below, in order}}

---

## Requirements

| Tool | Version |
|---|---|
| PostgreSQL server | {{e.g. any supported; 13+ for the test helpers}} |
| `psql` / `pg_restore` | {{e.g. 10+ (unchanged)}} |
| `debee.py` | Python {{3.7+}} |
| `debee.sh` | Bash {{4.3+}}, Python 3 for `runTests` / `prepareVersionTable` |
| `debee.ps1` | Windows PowerShell 5.1 or PowerShell 7+ |

---

## Upgrade checklist

**{{Audience: Everyone / Migration authors / Test authors / CI and Makefiles / debee.ps1 users …}}**

- [ ] {{What to change, imperative, with the old → new names inline.}}
      ([details](#{{anchor}}))

**{{Another audience}}**

- [ ] Nothing required: {{why}}.

---

## Breaking changes

### {{One change per ###: what it was, what it is now, why; Before → Now table for several pairs}}

---

## Behaviour changes

## New features

## Visible changes without a migration

## Fixes

## Documentation

## Internal

<!--
Rules (adapted from the BlissFramework rulebook, guidelines/web-components/release-notes.md):
- File: release-notes/<version>.md, no "v". Required for every minor, major and pre-release; a
  patch with only Fixed / Internal CHANGELOG entries may skip it (the release body is then the
  CHANGELOG section).
- Baseline: the last released (tagged) version. Versions that were never tagged are folded in and
  the opening paragraph says so.
- Sections in the order above; drop empty ones except Requirements and Upgrade checklist.
- Every breaking / behaviour change has at least one checklist item, and every item links to
  its explanation.
- Engineer to engineer: real names in backticks, the reason for every change, the setting that
  restores the old behaviour. Paraphrase the CHANGELOG, don't paste it.
- Delete this comment. bash .github/scripts/check-release.sh <version> rejects leftover {{ }}.
-->
