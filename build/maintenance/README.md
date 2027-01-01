# Identity package maintenance

Keeps the MSAL (`Microsoft.Identity.Client*`) and Microsoft.Identity.Web packages that the samples already use on the latest stable release. It never adds a library from either family.

## How a run works

1. **Detect.** Find the direct references in the sample projects and the newest release of each family. Stop if everything is current or an open pull request already changes one of those projects.
2. **Plan.** An AI planner proposes versions from the verified releases. The first proposal changes identity packages only. If NuGet then reports a new advisory or a version conflict, the planner may also raise the dependency NuGet named, to the first fixed version in the same major.
3. **Diagnose.** A job without AI or publishing access builds and tests the base and the candidate, and records new failures, new warnings and the API differences between the package versions.
4. **Repair.** Only when something broke or new warnings appeared, an AI planner finds the cause and a separate AI implementer writes the source edits. The result is diagnosed again, and one further repair attempt is allowed.
5. **Validate.** Linux and Windows jobs rebuild the candidate from the base and check release evidence, advisories, all sample builds, the tests and the restored package hashes.
6. **Fall back.** If the latest release does not pass, the same steps run once more for the release before it, provided that is still an upgrade.
7. **Publish.** A separate job recreates the candidate, requires the same Git tree as both validation jobs, and opens the pull request with the GitHub App. It runs no AI and no sample or package code.

A rejected attempt is shown in the run summary. The run fails if no candidate passes.

## What is enforced

| Area | Rule |
|---|---|
| Releases | Listed on NuGet.org, stable, built from a commit in the official repository, usable on `net8.0`, with a published GitHub release. One version still waiting for its GitHub release is passed over. |
| Companions | `Microsoft.IdentityModel.*` references may be aligned during an update but never start one. |
| Advisories | NuGet audit of direct and transitive packages for every sample project, compared with the exact base. New or worse findings block, and so does missing advisory data. |
| AI access | Agents can only read a prepared directory. They have no shell, network tools or write access. |
| AI edits | Exact replacements in existing sample `.cs` files. Tests, projects, workflows and this tooling are out of reach. Suppressions, disabled validation and removed authorization are rejected. |
| Unsupported | Lockfiles, central package management, and conditional or variable versions stop the run until the updater supports them. |

## Setup

- **AI.** The jobs use Copilot CLI with the job token and `copilot-requests: write`. The repository's owner must allow Copilot CLI requests from Actions.
- **Publisher.** Install the GitHub App on this repository only, with Contents and Pull requests write access. In the `maintenance-publisher` environment, limited to the default branch, add the secret `MAINTENANCE_APP_PRIVATE_KEY` and the variable `MAINTENANCE_APP_CLIENT_ID`. Upstream must use `id4s-sample-maintenance-automation`; the test fork names its own App in `FORK_MAINTENANCE_APP_SLUG`.

Run the offline checks with `pwsh -NoProfile -File build/maintenance/Test-Maintenance.ps1`.
