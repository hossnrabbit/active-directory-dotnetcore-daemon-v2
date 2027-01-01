#requires -Version 7.2
# Entry point for the maintenance workflows. Each mode is one workflow step.
param([Parameter(Mandatory)][ValidateSet('detect', 'plan', 'diagnose', 'repair', 'validate', 'prepare', 'publish')][string]$Mode)
. "$PSScriptRoot/Maintenance.ps1"
. "$PSScriptRoot/Repair.ps1"

$Work = Join-Path $env:RUNNER_TEMP 'maintenance'
$null = New-Item -ItemType Directory -Force $Work
function Output($Name, $Value) { Add-Content -LiteralPath $env:GITHUB_OUTPUT -Value "$Name=$Value" }
function Summary($Text) { Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $Text; Write-Host $Text }
function Save($Name, $Value) { ConvertTo-Json -InputObject $Value -Depth 12 | Set-Content -LiteralPath (Join-Path $Work $Name) }
function Load($Name) { Read-Json (Join-Path $Work $Name) }
function Test-Publishable($Paths) {
    $pr = Get-Overlap $env:GITHUB_REPOSITORY $env:GITHUB_REF_NAME $Paths
    if ($pr) { Summary "SKIP: open PR #$pr already changes these files."; return $false }
    $true
}

switch ($Mode) {
    detect {
        Assert-Base
        $inventory = @(Get-Inventory)
        if (!$inventory.Count) { Summary 'SKIP: no MSAL or IdWeb package is used.'; Output state none; return }
        $targets = Get-Targets $inventory
        $inventory | ForEach-Object { "$($_.path) $($_.id) $($_.current) -> $($targets[$_.family].version)" } | Write-Host
        if (!@(Get-Outdated $inventory $targets).Count) { Summary 'SKIP: every MSAL and IdWeb package is current.'; Output state current; return }
        if (!(Test-Publishable @($inventory | ForEach-Object { $_.path }))) { Output state overlap; return }
        Summary "Update available: $(@($targets.Keys | ForEach-Object { "$_ $($targets[$_].version)" }) -join ', ')."
        Output state ready
    }
    plan {
        Use-Sdk
        $inventory = @(Get-Inventory)
        $targets = Get-Targets $inventory ([int]$env:SKIP)
        if (!@(Get-Outdated $inventory $targets).Count) { throw 'No newer verified release to try.' }
        $base = Get-Audit
        if ($base.problems.Count) { throw "The base does not restore:`n$($base.problems -join "`n")" }
        $evidence = [ordered]@{}; $offers = @(); $rejected = @()
        # The first proposal changes identity packages only. Later ones may add dependencies NuGet proved necessary.
        foreach ($round in 1..3) {
            $context = [ordered]@{ references = $inventory; targets = $targets; offers = $offers; rejected = $rejected }
            $state = @{}
            $plan = Request-DependencyPlan $context {
                param($answer)
                $state.reason = $answer['reason']
                Resolve-Plan $inventory $targets $offers $answer
            }
            foreach ($key in @(Get-Changes $plan | ForEach-Object { "$($_.id)/$($_.to)" } | Sort-Object -Unique)) {
                $id, $version = $key -split '/'
                if (!$evidence.Contains($key)) { $evidence[$key] = Get-PackageEvidence $id $version }
            }
            $plan.base = Git rev-parse HEAD
            $null = Set-Candidate $plan
            $candidate = Get-Audit
            Reset-Candidate
            $worse = @(Compare-Audit $base $candidate)
            if (!$worse.Count -and !$candidate.downgrades.Count -and !$candidate.problems.Count) {
                $plan.targets = $targets; $plan.evidence = $evidence; $plan.reason = $state.reason
                $plan.advisories = [ordered]@{ base = $base.findings.Count; candidate = $candidate.findings.Count }
                Save plan.json $plan
                Summary "Plan accepted in round ${round}: $(@(Get-Changes $plan).Count) references. Advisory findings: $($base.findings.Count) before, $($candidate.findings.Count) after, none new or worse."
                Output ready true
                return
            }
            $rejected = @($worse | ForEach-Object { "New or worse advisory. $(Format-Findings $_)" }) +
                @($candidate.downgrades | ForEach-Object { "$($_.path) needs $($_.id) $($_.need) or later." }) + $candidate.problems
            Summary "Round $round rejected:`n``````text`n$($rejected -join "`n")`n``````"
            $known = @($offers | ForEach-Object { "$($_.path)|$($_.id)|$($_.to)" })
            $fresh = @(Get-RequiredOffers $worse $candidate.downgrades | Where-Object { "$($_.path)|$($_.id)|$($_.to)" -cnotin $known })
            if (!$fresh.Count) { break }
            $replaced = @($fresh | ForEach-Object { "$($_.path)|$($_.id)" })
            $offers = @($offers | Where-Object { "$($_.path)|$($_.id)" -cnotin $replaced }) + $fresh
        }
        throw 'BLOCKED: no proposal passed the restore and advisory checks.'
    }
    diagnose {
        Use-Sdk
        $plan = Load plan.json
        $first = !(Test-Path (Join-Path $Work 'repair.json'))
        if ($first) { Save repair.json ([ordered]@{ reason = ''; edits = @() }) }
        $repair = Load repair.json
        $before = Invoke-Checks
        $docs = Get-ApiDocs
        $null = Set-Candidate $plan $repair
        $after = Invoke-Checks
        $new = { param($kind) $old = @($before[$kind] | ForEach-Object { $_.key }); @($after[$kind] | Where-Object { $_.key -cnotin $old } | Select-Object -First 100) }
        $report = [ordered]@{
            errors = @(& $new errors); failedTests = @($after.failedTests); newWarnings = @(& $new warnings)
            earlierEdits = @($repair.edits)
        }
        $null = New-Item -ItemType Directory -Force (Join-Path $Work 'evidence')
        Save evidence/diagnostics.json $report
        Save evidence/plan.json $plan
        Write-ApiEvidence $docs (Get-ApiDocs) (Join-Path $Work 'evidence/api')
        $failures = $report.errors.Count + $report.failedTests.Count
        # Warnings are worth one look; only failures justify the repair attempt.
        $needed = $failures -gt 0 -or ($first -and $report.newWarnings.Count -gt 0)
        Summary "Diagnosis: $($report.errors.Count) new errors, $($report.failedTests.Count) failed tests, $($report.newWarnings.Count) new warnings, $($after.passedTests) tests passed. AI repair needed: $needed."
        Output needed "$needed".ToLowerInvariant()
    }
    repair {
        $agent = Join-Path $Work 'agent'
        $null = New-Item -ItemType Directory -Force $agent
        Copy-Item (Join-Path $Work 'evidence') $agent -Recurse
        foreach ($path in Get-Sources) {
            $to = Join-Path $agent 'source' $path
            $null = New-Item -ItemType Directory -Force (Split-Path $to)
            Copy-Item -LiteralPath $path $to
        }
        $repair = Request-Repair $agent
        Save repair.json $repair
        Summary "AI repair proposed $(@($repair.edits).Count) source edits."
    }
    validate {
        Use-Sdk
        $plan = Load plan.json
        Assert-Evidence $plan
        $base = Get-Audit
        $tree = Set-Candidate $plan (Load repair.json)
        $candidate = Get-Audit
        $worse = @(Compare-Audit $base $candidate)
        if ($worse.Count -or $candidate.downgrades.Count -or $candidate.problems.Count) {
            throw "BLOCKED: restore or advisory regression.`n$(Format-Findings $worse)`n$($candidate.problems -join "`n")"
        }
        if ($candidate.findings.Count) { Summary "Findings the base already has:`n``````text`n$(Format-Findings $candidate.findings)`n``````" }
        $checks = Invoke-Checks
        if ($checks.errors.Count -or $checks.failedTests.Count -or !$checks.passedTests) {
            $report = Join-Path $Work 'failed-checks.json'
            Save failed-checks.json $checks
            throw "BLOCKED: candidate failed its checks.`n$(Get-Content -LiteralPath $report -Raw)"
        }
        Assert-Restored $plan
        Git diff --exit-code
        if ((Git write-tree) -cne $tree) { throw 'The checks changed the candidate.' }
        Summary "PASS on ${env:RUNNER_OS}: release evidence, advisories ($($base.findings.Count) before, $($candidate.findings.Count) after, none new or worse), $(@(Get-Projects).Count) Release builds and $($checks.passedTests) tests. Live sign-in was not run. Tree ``$tree``."
        Output "tree_$env:RUNNER_OS" $tree
    }
    prepare {
        # Clean checkout of the trusted base. Rebuilds the candidate from its plan; runs no sample or package code.
        Assert-Base
        $plan = Load plan.json
        $repair = Load repair.json
        $slug = Get-ExpectedApp $env:GITHUB_REPOSITORY $env:FORK_APP_SLUG
        $bot = Get-GitHub "users/$([uri]::EscapeDataString("${slug}[bot]"))"
        if ($bot.login -cne "${slug}[bot]" -or $bot.id -notmatch '^[1-9]\d*$') { throw 'Cannot verify bot identity.' }
        $tree = Set-Candidate $plan $repair
        if ($tree -cne $env:TREE_LINUX -or $tree -cne $env:TREE_WINDOWS) { throw 'Not the candidate that passed on both platforms.' }
        $paths = @(Git diff --cached --name-only)
        if (!(Test-Publishable @(@(Get-Inventory | ForEach-Object { $_.path }) + $paths | Sort-Object -Unique))) { return }
        $names = @($plan.targets.Keys | Where-Object { $_ -cne 'IdentityModel' } | ForEach-Object { "$($_ -creplace '^IdWeb$', 'Microsoft.Identity.Web') $($plan.targets[$_].version)" }) -join ' and '
        $title = "Update $names"
        Git -c "user.name=$($bot.login)" -c "user.email=$($bot.id)+$($bot.login)@users.noreply.github.com" commit -m $title -m 'Co-authored-by: Copilot <223556219+Copilot@users.noreply.github.com>'
        if ((Git rev-parse 'HEAD^{tree}') -cne $tree) { throw 'Commit does not match the candidate.' }
        Save title.json $title
        [IO.File]::WriteAllText((Join-Path $Work 'body.md'), (New-PullRequestBody $plan $repair (Git rev-parse HEAD)))
        Output publish true
    }
    publish {
        if ($env:APP_SLUG -cne (Get-ExpectedApp $env:GITHUB_REPOSITORY $env:FORK_APP_SLUG) -or $env:INSTALLATION_ID -notmatch '^[1-9]\d*$' -or !$env:GH_TOKEN) { throw 'Unexpected publisher App.' }
        $head = Git rev-parse HEAD
        $paths = @(@(Get-Inventory | ForEach-Object { $_.path }) + @(Git diff --name-only 'HEAD^' HEAD) | Sort-Object -Unique)
        if (!(Test-Publishable $paths)) { return }
        Assert-Base -Committed
        $branch = "maintenance/dependencies-$env:GITHUB_RUN_ID-$env:GITHUB_RUN_ATTEMPT"
        Git -c credential.helper= -c 'credential.helper=!gh auth git-credential' push "--force-with-lease=refs/heads/${branch}:" "https://github.com/$env:GITHUB_REPOSITORY.git" "HEAD:refs/heads/$branch"
        $request = [ordered]@{ title = (Load title.json); head = $branch; base = $env:GITHUB_REF_NAME; body = [IO.File]::ReadAllText((Join-Path $Work 'body.md')) }
        $pr = Invoke-RestMethod -Method Post -Uri "https://api.github.com/repos/$env:GITHUB_REPOSITORY/pulls" `
            -Headers @{ Authorization = "Bearer $env:GH_TOKEN"; Accept = 'application/vnd.github+json' } `
            -ContentType 'application/json' -MaximumRedirection 0 -TimeoutSec 30 -Body (ConvertTo-Compact $request)
        if ($pr.head.sha -cne $head -or $pr.head.repo.full_name -cne $env:GITHUB_REPOSITORY -or
            $pr.base.repo.full_name -cne $env:GITHUB_REPOSITORY -or $pr.user.login -cne "$env:APP_SLUG[bot]") { throw "Inspect $($pr.html_url) manually: unexpected metadata." }
        Summary "Opened $($pr.html_url) at ``$head``. It needs human review; nothing merges it automatically."
    }
}
