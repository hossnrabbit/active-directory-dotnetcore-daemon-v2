#requires -Version 7.2
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$Utf8 = [Text.UTF8Encoding]::new($false, $true)
$Upstream = 'Azure-Samples/active-directory-dotnetcore-daemon-v2'
$TestFork = 'hossnrabbit/active-directory-dotnetcore-daemon-v2'
$UpstreamApp = 'id4s-sample-maintenance-automation'

# MSAL and IdWeb trigger an update. IdentityModel is only updated alongside them.
$Families = [ordered]@{
    MSAL          = @{ pattern = '^Microsoft\.Identity\.Client(\.|$)'; repo = 'AzureAD/microsoft-authentication-library-for-dotnet' }
    IdWeb         = @{ pattern = '^Microsoft\.Identity\.Web(\.|$)'; repo = 'AzureAD/microsoft-identity-web' }
    IdentityModel = @{ pattern = '^(Microsoft\.IdentityModel\.|System\.IdentityModel\.Tokens\.Jwt$)'; repo = 'AzureAD/azure-activedirectory-identitymodel-extensions-for-dotnet' }
}
$Severities = @{ NU1901 = 1; NU1902 = 2; NU1903 = 3; NU1904 = 4 }

function Git {
    $result = & (Get-Command git -CommandType Application | Select-Object -First 1).Source @args
    if ($LASTEXITCODE) { throw "Git command failed ($LASTEXITCODE)." }
    $result
}
function ConvertTo-Compact($Value) { ConvertTo-Json -InputObject $Value -Depth 12 -Compress }
function Read-Json($Path) { ConvertFrom-Json -AsHashtable -InputObject ([IO.File]::ReadAllText($Path)) }
function Test-Version($Value) { $Value -is [string] -and $Value -cmatch '^\d+\.\d+\.\d+$' }
function Get-Family($Id) {
    foreach ($name in $Families.Keys) { if ($Id -match $Families[$name].pattern) { return $name } }
}
function Get-Changes($Plan) { @($Plan.updates) + @($Plan.required) | Where-Object { $_ } }

# --- Inventory ---

function Get-Projects { Git ls-files -- '*.csproj' | Where-Object { $_ -notlike 'tests/*' } | Sort-Object }
function Get-TestProjects { Git ls-files -- 'tests/*.csproj' | Sort-Object }

function Read-Project($Path) {
    $text = $Utf8.GetString([IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $Path)))
    $xml = [xml]($text.TrimStart([char]0xfeff))
    $tfms = @($xml.SelectNodes('//TargetFramework|//TargetFrameworks'))
    if ($tfms.Count -ne 1 -or $tfms[0].InnerText -cne 'net8.0' -or
        $tfms[0].SelectSingleNode('ancestor-or-self::*[@Condition]')) { throw "Review runtime policy for $Path." }
    $refs = [ordered]@{}
    foreach ($r in $xml.SelectNodes('//PackageReference')) {
        $id = $r.GetAttribute('Include')
        $version = $r.GetAttribute('Version')
        $simple = $id -and (Test-Version $version) -and $r.Attributes.Count -eq 2 -and
            !$r.HasChildNodes -and !$r.SelectSingleNode('ancestor-or-self::*[@Condition]')
        if (!$id) { $id = $r.GetAttribute('Update') + $r.GetAttribute('Remove') }
        if ((Get-Family $id) -and (!$simple -or $refs.Contains($id))) { throw "Unsupported identity reference $id in $Path." }
        # An empty version marks a reference the updater must leave alone.
        $refs[$id] = if ($simple) { $version } else { '' }
    }
    [ordered]@{ text = $text; refs = $refs }
}

function Get-Inventory {
    if (@(Git ls-files -- '*packages.lock.json' '*Directory.Packages.props').Count) {
        throw 'Lockfile or central package management detected; extend the updater before using it.'
    }
    foreach ($path in Get-Projects) {
        foreach ($kv in (Read-Project $path).refs.GetEnumerator()) {
            $family = Get-Family $kv.Key
            if ($family) { [ordered]@{ path = $path; id = $kv.Key; family = $family; current = $kv.Value } }
        }
    }
}

# --- Release evidence ---

function Get-GitHub($Path) {
    $headers = @{ Accept = 'application/vnd.github+json'; 'X-GitHub-Api-Version' = '2022-11-28' }
    if ($env:READ_TOKEN) { $headers.Authorization = "Bearer $env:READ_TOKEN" }
    Invoke-RestMethod "https://api.github.com/$Path" -Headers $headers -MaximumRedirection 0 -TimeoutSec 30
}
function Get-GitHubRelease($Repo, $Version) {
    try { $release = Get-GitHub "repos/$Repo/releases/tags/$Version" } catch {
        $response = $_.Exception.PSObject.Properties['Response']
        if ($response -and $response.Value -and [int]$response.Value.StatusCode -eq 404) { return $null }
        throw
    }
    if ($release.draft -or $release.prerelease) { return $null }
    $release
}
function Get-NuGetJson($Uri) { Invoke-RestMethod $Uri -TimeoutSec 30 }
function Get-NuGetBytes($Uri) {
    $client = [Net.Http.HttpClient]::new()
    try {
        $client.Timeout = [TimeSpan]::FromSeconds(60)
        $client.MaxResponseContentBufferSize = 64MB
        $bytes = $client.GetByteArrayAsync($Uri).GetAwaiter().GetResult()
        , $bytes
    } finally { $client.Dispose() }
}
function Get-StableVersions($Id) {
    $index = Get-NuGetJson "https://api.nuget.org/v3-flatcontainer/$($Id.ToLowerInvariant())/index.json"
    $stable = @($index.versions | Where-Object { Test-Version $_ } | Sort-Object { [version]$_ } -Descending -Unique)
    if (!$stable.Count) { throw "No stable NuGet version for $Id." }
    $stable
}
function Test-Listed($Id, $Version) {
    $leaf = Get-NuGetJson "https://api.nuget.org/v3/registration5-gz-semver2/$($Id.ToLowerInvariant())/$Version.json"
    if ($leaf.listed -isnot [bool]) { throw "No listing evidence for $Id $Version." }
    $leaf.listed
}

# Everything needed to trust one exact package version. Validation repeats this and compares.
function Get-PackageEvidence($Id, $Version) {
    if (!(Test-Version $Version) -or !(Test-Listed $Id $Version)) { throw "$Id $Version is not a listed stable release." }
    $family = Get-Family $Id
    $lower = $Id.ToLowerInvariant()
    $package = "https://api.nuget.org/v3-flatcontainer/$lower/$Version/$lower.$Version.nupkg"
    $bytes = Get-NuGetBytes $package
    $zip = [IO.Compression.ZipArchive]::new([IO.MemoryStream]::new($bytes, $false))
    try {
        $entry = @($zip.Entries | Where-Object { $_.FullName -ieq "$Id.nuspec" })
        if ($entry.Count -ne 1 -or $entry[0].Length -gt 1MB) { throw "Invalid manifest for $Id." }
        $reader = [IO.StreamReader]::new($entry[0].Open())
        try { $spec = [xml]$reader.ReadToEnd() } finally { $reader.Dispose() }
        $assets = @($zip.Entries | Where-Object { $_.FullName -imatch '^(ref|lib)/(net8\.0|netstandard2\.[01])/[^/]+\.dll$' })
    } finally { $zip.Dispose() }
    $field = { param($path) $spec.CreateNavigator().Evaluate("string(/*/*[local-name()='metadata']/$path)") }
    $repo = (& $field "*[local-name()='repository']/@url") -replace '^https://github\.com/', '' -replace '(\.git)?/?$', ''
    $commit = & $field "*[local-name()='repository']/@commit"
    $expected = if ($family) { $repo -ieq $Families[$family].repo } else { $repo -cmatch '^dotnet/[\w.-]+$' }
    if ((& $field "*[local-name()='id']") -ine $Id -or (& $field "*[local-name()='version']") -cne $Version -or
        !$expected -or $commit -cnotmatch '^[a-f0-9]{40}$') { throw "Unverified package source for $Id $Version." }
    if (!$assets.Count) { throw "$Id $Version has no net8.0-compatible assets." }
    if ((Get-GitHub "repos/$repo/git/commits/$commit").sha -cne $commit) { throw "Source commit unavailable for $Id $Version." }
    $release = $null
    if ($family) {
        $release = Get-GitHubRelease $repo $Version
        if (!$release) { throw "No published GitHub release for $Id $Version." }
    }
    [ordered]@{
        id = $Id; version = $Version; package = $package
        sha512 = [Convert]::ToBase64String([Security.Cryptography.SHA512]::HashData($bytes))
        source = "https://github.com/$repo/commit/$commit"
        release = if ($release) { $release.html_url } else { '' }
    }
}

# Newest version that every used package of the family published and that has a GitHub release.
# One version still waiting for its release is passed over; $Skip selects the preceding verified one.
function Get-FamilyTarget($Repo, $Ids, [int]$Skip) {
    $common = $null
    foreach ($id in $Ids) {
        $versions = @(Get-StableVersions $id)
        $common = if ($null -eq $common) { $versions } else { @($common | Where-Object { $_ -cin $versions }) }
    }
    $missing = 0
    foreach ($version in $common) {
        if (@($Ids | Where-Object { !(Test-Listed $_ $version) }).Count) { continue }
        $release = Get-GitHubRelease $Repo $version
        if (!$release) {
            if (++$missing -gt 1) { break }
            Write-Host "No published GitHub release for $Repo $version; considering the preceding stable version."
            continue
        }
        if ($Skip-- -gt 0) { continue }
        $notes = "$($release.body)"
        return [ordered]@{ version = $version; release = $release.html_url; notes = $notes.Substring(0, [Math]::Min(8000, $notes.Length)) }
    }
    throw "No verified stable release for $Repo."
}
function Get-Targets($Inventory, [int]$Skip = 0) {
    $targets = [ordered]@{}
    foreach ($name in $Families.Keys) {
        $ids = @($Inventory | Where-Object { $_.family -ceq $name } | ForEach-Object { $_.id } | Sort-Object -Unique)
        if ($ids.Count) { $targets[$name] = Get-FamilyTarget $Families[$name].repo $ids $Skip }
    }
    $targets
}
function Get-Outdated($Inventory, $Targets) {
    $Inventory | Where-Object { $_.family -cne 'IdentityModel' -and [version]$Targets[$_.family].version -gt [version]$_.current }
}

# --- Open pull requests ---

# Returns the number of an open PR that changes any of the paths, or 0.
function Get-Overlap($Repo, $Base, $Paths) {
    for ($page = 1; ; $page++) {
        $pulls = @(Get-GitHub "repos/$Repo/pulls?state=open&base=$([uri]::EscapeDataString($Base))&per_page=100&page=$page" | ForEach-Object { $_ })
        foreach ($pr in $pulls) {
            $endpoint = "repos/$Repo/pulls/$($pr.number)"
            $total = (Get-GitHub $endpoint).changed_files
            if ($total -gt 3000) { throw 'PR file list exceeds GitHub coverage.' }
            $seen = 0
            for ($n = 1; $seen -lt $total; $n++) {
                $files = @(Get-GitHub "$endpoint/files?per_page=100&page=$n" | ForEach-Object { $_ })
                if (!$files.Count) { throw 'Incomplete PR file list.' }
                foreach ($file in $files) {
                    $old = $file.PSObject.Properties['previous_filename']
                    if ($file.filename -cin $Paths -or ($old -and $old.Value -cin $Paths)) { return $pr.number }
                }
                $seen += $files.Count
            }
        }
        if ($pulls.Count -lt 100) { return 0 }
    }
}

# --- Production advisories, as NuGet records them during restore ---

function Invoke-Dotnet {
    # Projects and packages never get the job token.
    $token = $env:READ_TOKEN
    $env:READ_TOKEN = $null
    try { & dotnet @args 2>&1 | ForEach-Object { "$_" } } finally { $env:READ_TOKEN = $token }
}
function Use-Sdk {
    if (Test-Path global.json) { throw 'Review SDK selection policy.' }
    # Hosted images also carry newer SDKs. Writing to the parent directory keeps the checkout clean.
    [IO.File]::WriteAllText((Join-Path (Split-Path $PWD.Path) 'global.json'), '{"sdk":{"version":"8.0.100","rollForward":"latestFeature"}}')
    $version = Invoke-Dotnet --version
    if ($LASTEXITCODE -or "$version" -notmatch '^8\.0\.') { throw ".NET 8 SDK required, found: $version" }
}
function Clear-Build {
    foreach ($project in @(Get-Projects) + @(Get-TestProjects)) {
        foreach ($name in 'bin', 'obj') {
            $dir = Join-Path (Split-Path $project) $name
            if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
        }
    }
}
function Get-AssetsPath($Project) { Join-Path $PWD (Split-Path $Project) 'obj' 'project.assets.json' }

function Read-AuditLog($Path, $Assets) {
    $settings = $Assets['project']['restore']['restoreAuditProperties']
    if (!$settings -or $settings['enableAudit'] -cne 'true' -or $settings['auditMode'] -cne 'all') { throw "NuGet audit did not run for $Path." }
    $audit = @{ findings = @(); downgrades = @(); problems = @() }
    foreach ($log in @($Assets['logs'] | Where-Object { $_ })) {
        $code = $log['code']; $message = "$($log['message'])"
        if ($code -cin 'NU1900', 'NU1905') { throw "Missing advisory data for ${Path}: $message" }
        if ($Severities.ContainsKey($code)) {
            if ($message -notmatch "Package '(?<id>[^']+)' (?<version>\S+) has a known (?<severity>\w+) severity vulnerability, (?<url>https://github\.com/advisories/GHSA-[\w-]+)") {
                throw "Unreadable advisory for ${Path}: $message"
            }
            $audit.findings += [ordered]@{
                path = $Path; id = $Matches.id; version = $Matches.version; severity = $Matches.severity
                rank = $Severities[$code]; advisory = $Matches.url
            }
        } elseif ($code -ceq 'NU1605') {
            if ($message -notmatch 'Detected package downgrade: (?<id>\S+) from (?<need>\d+\.\d+\.\d+) to ') { throw "Unreadable downgrade for ${Path}: $message" }
            $audit.downgrades += [ordered]@{ path = $Path; id = $Matches.id; need = $Matches.need }
        } elseif ($log['level'] -ceq 'Error') { $audit.problems += "${Path}: $code $message" }
    }
    $audit
}
function Get-Audit {
    $all = @{ findings = @(); downgrades = @(); problems = @() }
    Clear-Build
    foreach ($project in Get-Projects) {
        $output = Invoke-Dotnet restore $project --force --nologo --source https://api.nuget.org/v3/index.json '-p:NuGetAudit=true' '-p:NuGetAuditMode=all' '-p:NuGetAuditLevel=low'
        $failed = $LASTEXITCODE -ne 0
        $assets = Get-AssetsPath $project
        if (!(Test-Path -LiteralPath $assets)) { throw "Restore left no evidence for ${project}:`n$($output -join "`n")" }
        $audit = Read-AuditLog $project (Read-Json $assets)
        if ($failed -and !$audit.downgrades.Count -and !$audit.problems.Count) { throw "Restore failed for ${project}:`n$($output -join "`n")" }
        foreach ($key in 'findings', 'downgrades', 'problems') { $all[$key] += $audit[$key] }
    }
    $all
}
# Findings that the base does not have for the same project and package, or has at a lower severity.
function Compare-Audit($Base, $Candidate) {
    $before = @{}
    foreach ($f in $Base.findings) {
        $key = "$($f.path)|$($f.id)|$($f.advisory)"
        $before[$key] = [Math]::Max($f.rank, [int]$before[$key])
    }
    $Candidate.findings | Where-Object { $_.rank -gt [int]$before["$($_.path)|$($_.id)|$($_.advisory)"] }
}
function Format-Findings($Findings) { @($Findings | ForEach-Object { "$($_.path): $($_.id) $($_.version) $($_.severity) $($_.advisory)" }) -join "`n" }

# --- Required dependencies: only packages NuGet already resolved and reported on ---

function Test-InRange($Version, $Range) {
    $v = [version]($Version -replace '-.*$', '')
    foreach ($part in $Range -split ',') {
        if ($part.Trim() -notmatch '^(?<op><=|>=|<|>|=) ?(?<bound>\d+(\.\d+){1,3})$') { return $false }
        $bound = [version]$Matches.bound
        $inside = switch ($Matches.op) {
            '<=' { $v -le $bound } '>=' { $v -ge $bound } '<' { $v -lt $bound } '>' { $v -gt $bound } '=' { $v -eq $bound }
        }
        if (!$inside) { return $false }
    }
    $true
}
function Get-RequiredOffers($Regressions, $Downgrades) {
    $wanted = @(foreach ($d in $Downgrades) { @{ path = $d.path; id = $d.id; to = $d.need; why = 'The updated packages need at least this version.' } })
    $wanted += @(foreach ($r in $Regressions) {
        $advisory = Get-GitHub "advisories/$(($r.advisory -split '/')[-1])"
        $major = ([version]($r.version -replace '-.*$', '')).Major
        $fix = $advisory.vulnerabilities | Where-Object {
            $_.package.ecosystem -ceq 'nuget' -and $_.package.name -ieq $r.id -and (Test-InRange $r.version $_.vulnerable_version_range)
        } | ForEach-Object { $_.first_patched_version } | Where-Object { (Test-Version $_) -and ([version]$_).Major -eq $major } | Select-Object -First 1
        if ($fix) { @{ path = $r.path; id = $r.id; to = $fix; why = "First version in this major without $($r.advisory)." } }
    })
    foreach ($group in $wanted | Where-Object { !(Get-Family $_.id) } | Group-Object { "$($_.path)|$($_.id)" }) {
        $pick = $group.Group | Sort-Object { [version]$_.to } -Descending | Select-Object -First 1
        $refs = (Read-Project $pick.path).refs
        $from = if ($refs.Contains($pick.id)) { $refs[$pick.id] } else { '' }
        if ($refs.Contains($pick.id) -and !$from) { throw "Unsupported reference to $($pick.id) in $($pick.path)." }
        if ($from -and [version]$pick.to -le [version]$from) { continue }
        [ordered]@{ path = $pick.path; id = $pick.id; from = $from; to = $pick.to; why = $pick.why }
    }
}

# --- Candidate ---

# Turns the planner's answer into exact edits, or rejects it.
function Resolve-Plan($Inventory, $Targets, $Offers, $Answer) {
    if ("$($Answer['reason'])".Trim().Length -notin 1..3000) { throw 'The plan needs a reason of at most 3000 characters.' }
    $proposed = @($Answer['updates'] | Where-Object { $_ })
    $pins = @($Answer['required'] | Where-Object { $_ })
    $updates = @(foreach ($ref in $Inventory) {
        $match = @($proposed | Where-Object { $_['path'] -ceq $ref.path -and $_['id'] -ceq $ref.id })
        $to = $Targets[$ref.family].version
        $newer = [version]$to -gt [version]$ref.current
        if (!$match.Count) {
            if ($newer -and $ref.family -cne 'IdentityModel') { throw "Missing update of $($ref.id) to $to in $($ref.path)." }
            continue
        }
        if ($match.Count -gt 1 -or !$newer -or $match[0]['to'] -cne $to) { throw "$($ref.id) in $($ref.path) may only move once, from $($ref.current) to a newer verified $to." }
        [ordered]@{ path = $ref.path; id = $ref.id; from = $ref.current; to = $to }
    })
    $required = @(foreach ($offer in $Offers) {
        if (@($pins | Where-Object { $_['path'] -ceq $offer.path -and $_['id'] -ceq $offer.id -and $_['to'] -ceq $offer.to }).Count) { $offer }
    })
    if ($updates.Count -ne $proposed.Count -or $required.Count -ne $pins.Count) { throw 'The plan repeats an entry or contains a package, path or version that was not offered.' }
    [ordered]@{ updates = $updates; required = $required }
}

function Get-RefLiteral($Id, $Version) { "<PackageReference Include=`"$Id`" Version=`"$Version`" />" }
function Edit-Once($Text, $Old, $New) {
    $at = $Text.IndexOf($Old, [StringComparison]::Ordinal)
    if ($at -lt 0 -or $Text.IndexOf($Old, $at + 1, [StringComparison]::Ordinal) -ge 0) { throw "Expected exactly one match for: $Old" }
    $Text.Remove($at, $Old.Length).Insert($at, $New)
}
function New-ProjectText($Path, $Text, $Plan) {
    $result = $Text
    foreach ($c in @(Get-Changes $Plan | Where-Object { $_.path -ceq $Path })) {
        if (!(Test-Version $c.to) -or $c.id -cnotmatch '^[A-Za-z][\w.]+$' -or ($c.from -and [version]$c.to -le [version]$c.from)) { throw 'Invalid dependency edit.' }
        if ($c.from) {
            $result = Edit-Once $result (Get-RefLiteral $c.id $c.from) (Get-RefLiteral $c.id $c.to)
            continue
        }
        # Already resolved transitively; raise it next to the identity package that brings it in.
        $anchor = [regex]::Match($result, '(?m)^([ \t]*)<PackageReference Include="Microsoft\.Identity[^"]*" Version="[^"]+" />(\r?\n)')
        if (!$anchor.Success -or $result.Contains("`"$($c.id)`"")) { throw "Cannot add $($c.id) to $Path." }
        $result = $result.Insert($anchor.Index + $anchor.Length, $anchor.Groups[1].Value + (Get-RefLiteral $c.id $c.to) + $anchor.Groups[2].Value)
    }
    $result
}

# Applies the plan and any source edits to a clean checkout of the base. Returns the Git tree.
function Set-Candidate($Plan, $Repair) {
    if ($Plan.base -cne (Git rev-parse HEAD) -or !@($Plan.updates).Count -or @(Git status --porcelain --untracked-files=all).Count) { throw 'Candidate needs the exact clean base.' }
    $projects = @(Get-Projects)
    $files = @{}
    foreach ($path in @(Get-Changes $Plan | ForEach-Object { $_.path } | Sort-Object -Unique)) {
        if ($path -cnotin $projects) { throw 'Candidate path is not a sample project.' }
        $files[$path] = New-ProjectText $path (Read-Project $path).text $Plan
    }
    if ($Repair) {
        $sources = Get-EditedSources $Repair
        foreach ($path in $sources.Keys) { $files[$path] = $sources[$path] }
    }
    foreach ($path in $files.Keys) { [IO.File]::WriteAllBytes((Join-Path $PWD $path), $Utf8.GetBytes($files[$path])) }
    $paths = @($files.Keys)
    Git add -- $paths
    if (Compare-Object $paths @(Git diff --cached --name-only) -CaseSensitive) { throw 'Unexpected candidate scope.' }
    Git write-tree
}
function Reset-Candidate { Git restore --source=HEAD --staged --worktree -- . }

function Assert-Evidence($Plan) {
    foreach ($key in @(Get-Changes $Plan | ForEach-Object { "$($_.id)/$($_.to)" } | Sort-Object -Unique)) {
        $id, $version = $key -split '/'
        if ((ConvertTo-Compact (Get-PackageEvidence $id $version)) -cne (ConvertTo-Compact $Plan.evidence[$key])) { throw "Release evidence changed for $key." }
    }
}
function Assert-Restored($Plan) {
    foreach ($c in @(Get-Changes $Plan)) {
        $assets = Read-Json (Get-AssetsPath $c.path)
        $key = "$($c.id)/$($c.to)"
        if (!$assets['targets']['net8.0'].Contains($key)) { throw "Not resolved: $($c.path) $key." }
        # The hash NuGet records leaves out the signature, so hash the restored package itself.
        $file = "$($c.id).$($c.to).nupkg".ToLowerInvariant()
        $package = @($assets['packageFolders'].Keys | ForEach-Object { [IO.Path]::Combine($_, $assets['libraries'][$key]['path'], $file) } | Where-Object { Test-Path -LiteralPath $_ })
        if ($package.Count -ne 1 -or [Convert]::ToBase64String([Security.Cryptography.SHA512]::HashData([IO.File]::ReadAllBytes($package[0]))) -cne $Plan.evidence[$key].sha512) {
            throw "Restored package differs from the verified release: $($c.path) $key."
        }
    }
}

# --- Trust boundary ---

function Assert-Target($Repo, $IsFork) {
    if (($Repo -ceq $Upstream -and !$IsFork) -or ($Repo -ceq $TestFork -and $IsFork)) { return }
    throw 'Repository is not authorized.'
}
function Get-ExpectedApp($Repo, $ForkApp) {
    if ($Repo -ceq $Upstream) { return $UpstreamApp }
    if ($Repo -ceq $TestFork -and $ForkApp -cmatch '^[a-z0-9][a-z0-9-]{1,62}$' -and $ForkApp -cne $UpstreamApp) { return $ForkApp }
    throw 'No publisher App is configured for this repository.'
}
function Assert-Base([switch]$Committed) {
    $repo = Get-GitHub "repos/$env:GITHUB_REPOSITORY"
    Assert-Target $repo.full_name $repo.fork
    if ($repo.full_name -cne $env:GITHUB_REPOSITORY -or $env:GITHUB_EVENT_NAME -cnotin 'workflow_dispatch', 'schedule' -or
        $env:GITHUB_REF -cne "refs/heads/$($repo.default_branch)") { throw 'Not the trusted default branch.' }
    $tip = Get-GitHub "repos/$env:GITHUB_REPOSITORY/git/ref/heads/$($repo.default_branch)"
    $base = if ($Committed) { Git rev-parse 'HEAD^' } else { Git rev-parse HEAD }
    if ($tip.object.sha -cne $env:GITHUB_SHA -or $base -cne $env:GITHUB_SHA) { throw 'Base moved; run the workflow again.' }
}

# --- Pull request text ---

# AI text is quoted inside a code fence, so it cannot mention people or add links.
function Format-AiText($Text) { ("$Text" -replace '[^\x20-\x7E\n]', ' ' -replace '`', "'").Trim() }

function New-PullRequestBody($Plan, $Repair, $Head) {
    $evidence = @($Plan.evidence.Keys | Where-Object { $_ -cin @(Get-Changes $Plan | ForEach-Object { "$($_.id)/$($_.to)" }) } | ForEach-Object {
        $e = $Plan.evidence[$_]
        $release = if ($e.release) { "[release]($($e.release)), " } else { '' }
        "* $($e.id) $($e.version): $release[source]($($e.source)), [package]($($e.package))"
    })
    $purpose = @('* Update the packages below to verified stable releases.', '', '| Project | Package | From | To |', '|---|---|---|---|') +
        @(Get-Changes $Plan | ForEach-Object { "| $($_.path) | $($_.id) | $(if ($_.from) { $_.from } else { 'transitive' }) | $($_.to) |" })
    if (@($Plan.required).Count) {
        $purpose += @('', 'Required by the update:', '') + @($Plan.required | ForEach-Object { "$($_.id) $($_.to): $($_.why)" } | Sort-Object -Unique | ForEach-Object { "* $_" })
    }
    $sources = @($Repair.edits | ForEach-Object { $_.path } | Sort-Object -Unique)
    $check = @('* The package changes and the reasons below. AI proposed them; the checks are independent of it.')
    $check += if ($sources.Count) { @('* Source changes written by AI:') + @($sources | ForEach-Object { "  * ``$_``" }) } else { '* No source change was needed.' }
    $check += '* Sign-in against a live tenant. The automation does not run it.'
    $other = @("Advisory findings in the samples, restored on Linux: $($Plan.advisories.base) before, $($Plan.advisories.candidate) after, none new or worse.",
        'Every sample built in Release and the existing tests passed on Linux and Windows before this PR was opened.', '') + $evidence +
        @('', 'AI planner:', '```text', (Format-AiText $Plan.reason), '```')
    if ($Repair.reason) { $other += @('', 'AI repair planner:', '```text', (Format-AiText $Repair.reason), '```') }
    $tests = @(Get-Projects | ForEach-Object { "dotnet build $_ -c Release  # passed" }) + @(Get-TestProjects | ForEach-Object { "dotnet test $_ -c Release  # passed" })

    $body = [IO.File]::ReadAllText((Resolve-Path '.github/PULL_REQUEST_TEMPLATE.md')).Replace("`r`n", "`n")
    $body = Edit-Once $body "it solve or functionality does it add? -->`n* ..." "it solve or functionality does it add? -->`n$($purpose -join "`n")"
    $body = Edit-Once $body "are valid`n* ..." "are valid`n$($check -join "`n")"
    $body = Edit-Once $body '[ ] No' '[x] No'
    $body = Edit-Once $body '[ ] Other... Please describe:' '[x] Other... Please describe: dependency update'
    $body = Edit-Once $body '[repo-address]' "https://github.com/$env:GITHUB_REPOSITORY.git"
    $body = Edit-Once $body '[repo-name]' ($env:GITHUB_REPOSITORY -split '/')[-1]
    $body = Edit-Once $body "[branch-name]`nnpm install" $Head
    $body = Edit-Once $body "```````n``````" "```````n$($tests -join "`n")`n``````"
    "$($body.TrimEnd())`n$($other -join "`n")`n"
}