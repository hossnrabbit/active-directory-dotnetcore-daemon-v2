#requires -Version 7.2
# Offline checks: no NuGet, GitHub, AI or tenant access.
. "$PSScriptRoot/Maintenance.ps1"
. "$PSScriptRoot/Repair.ps1"
$passed = 0
function Case($Name, $Test) {
    & $Test
    $script:passed++
    Write-Host "PASS $Name"
}
function Check($Condition, $Message) { if (!$Condition) { throw $Message } }
function Rejects($Code, $Expected) {
    try { & $Code | Out-Null } catch {
        if ($_.Exception.Message -like "*$Expected*") { return }
        throw
    }
    throw "Expected failure containing: $Expected"
}

$inventory = @(Get-Inventory)
$ref = $inventory | Where-Object { $_.family -ceq 'IdWeb' } | Select-Object -First 1
$targets = [ordered]@{}
foreach ($family in @($inventory | ForEach-Object { $_.family } | Sort-Object -Unique)) { $targets[$family] = @{ version = '90.0.0' } }
$offer = [ordered]@{ path = $ref.path; id = 'Sample.Transitive'; from = ''; to = '1.0.1'; why = 'Fixed version.' }
function New-Answer {
    @{
        reason = 'Newer releases.'
        updates = @($inventory | Where-Object { $_.family -cne 'IdentityModel' } | ForEach-Object { @{ path = $_.path; id = $_.id; to = '90.0.0' } })
        required = @()
    }
}

Case 'discovery finds used packages and refuses reference forms it cannot edit' {
    Check ($ref -and @($inventory | Where-Object { !$_.family }).Count -eq 0) 'IdWeb reference not found.'
    Check (!(Get-Family 'Microsoft.Identity.Web.Future.Sample').Equals('MSAL') -and !(Get-Family 'Microsoft.Identity.Abstractions')) 'Wrong family.'
    $file = Join-Path ([IO.Path]::GetTempPath()) "$([guid]::NewGuid()).csproj"
    try {
        foreach ($form in 'Include="Microsoft.Identity.Web" Version="$(V)"', 'Include="Microsoft.Identity.Client" Version="4.1.0" Condition="true"', 'Update="Microsoft.Identity.Web" Version="4.1.0"') {
            Set-Content $file "<Project><PropertyGroup><TargetFramework>net8.0</TargetFramework></PropertyGroup><ItemGroup><PackageReference $form /></ItemGroup></Project>"
            Rejects { Read-Project $file } 'Unsupported identity reference'
        }
    } finally { Remove-Item $file -ErrorAction Ignore }
}

Case 'target is the newest version every package lists with a published release' {
    function Get-NuGetJson($Uri) {
        if ($Uri -like '*/index.json') { return @{ versions = @('4.2.0', '4.9.0', '4.10.0', '4.11.0', '4.12.0', '5.0.0-preview') + $(if ($Uri -like '*/b/*') { @() } else { '6.0.0' }) } }
        @{ listed = $Uri -notlike '*/4.12.0.json' }
    }
    function Get-GitHubRelease($Repo, $Version) { if ($Version -cin $released) { @{ html_url = "r/$Version"; body = 'notes' } } }
    $released = '4.11.0', '4.10.0', '4.9.0'
    Check ((Get-FamilyTarget r @('a', 'b') 0).version -ceq '4.11.0') 'Wrong latest version.'
    Check ((Get-FamilyTarget r @('a', 'b') 1).version -ceq '4.10.0') 'Wrong earlier version.'
    $released = '4.10.0', '4.9.0'
    Check ((Get-FamilyTarget r @('a', 'b') 0).version -ceq '4.10.0') 'Unreleased version not passed over.'
    $released = , '4.9.0'
    Rejects { Get-FamilyTarget r @('a', 'b') 0 } 'No verified stable release'
}

Case 'package evidence needs matching listing, source commit, assets and release' {
    function Get-NuGetJson { @{ listed = $listed } }
    function Get-NuGetBytes {
        $stream = [IO.MemoryStream]::new()
        $zip = [IO.Compression.ZipArchive]::new($stream, 'Create', $true)
        $writer = [IO.StreamWriter]::new($zip.CreateEntry("$id.nuspec").Open())
        $writer.Write("<package><metadata><id>$id</id><version>4.10.0</version><repository url=`"https://github.com/$repo`" commit=`"$('a' * 40)`"/></metadata></package>")
        $writer.Dispose()
        $null = $zip.CreateEntry("lib/$tfm/sample.dll")
        $zip.Dispose()
        , $stream.ToArray()
    }
    function Get-GitHub { @{ sha = $knownCommit } }
    function Get-GitHubRelease { $published }
    $id = 'Microsoft.Identity.Web'; $repo = $Families.IdWeb.repo; $tfm = 'net8.0'; $knownCommit = 'a' * 40; $listed = $true; $published = @{ html_url = 'r' }
    Check ((Get-PackageEvidence $id 4.10.0).sha512.Length -eq 88) 'Missing hash.'
    $published = $null; Rejects { Get-PackageEvidence $id 4.10.0 } 'No published GitHub release'
    $knownCommit = 'b' * 40; Rejects { Get-PackageEvidence $id 4.10.0 } 'Source commit unavailable'
    $tfm = 'net10.0'; Rejects { Get-PackageEvidence $id 4.10.0 } 'no net8.0-compatible assets'
    $repo = 'example/other'; Rejects { Get-PackageEvidence $id 4.10.0 } 'Unverified package source'
    $listed = $false; Rejects { Get-PackageEvidence $id 4.10.0 } 'not a listed stable release'
}

Case 'overlap covers every page and renamed files, and fails on incomplete lists' {
    function Get-GitHub($Path) {
        if ($Path -match 'pulls\?') { return [pscustomobject]@{ number = 7 } }
        if ($Path -match '/files\?.*page=1$') { return 1..100 | ForEach-Object { [pscustomobject]@{ filename = "$_.txt" } } }
        if ($Path -match '/files\?') { if (!$missing) { [pscustomobject]@{ filename = 'new'; previous_filename = 'old.csproj' } }; return }
        [pscustomobject]@{ changed_files = 101 }
    }
    $missing = $false
    Check ((Get-Overlap $TestFork master @('old.csproj')) -eq 7) 'Rename not detected.'
    Check ((Get-Overlap $TestFork master @('other')) -eq 0) 'Unexpected overlap.'
    $missing = $true
    Rejects { Get-Overlap $TestFork master @('other') } 'Incomplete PR file list'
}

Case 'planner may only choose offered packages and verified targets' {
    $plan = Resolve-Plan $inventory $targets @($offer) (New-Answer)
    Check ($plan.updates.Count -eq (New-Answer).updates.Count -and !$plan.required.Count) 'Valid plan rejected.'
    $a = New-Answer; $a.required = @(@{ path = $offer.path; id = $offer.id; to = $offer.to })
    Check ((Resolve-Plan $inventory $targets @($offer) $a).required.Count -eq 1) 'Offer not accepted.'
    Rejects { Resolve-Plan $inventory $targets @() $a } 'not offered'
    $a = New-Answer; $a.updates[0].to = '91.0.0'; Rejects { Resolve-Plan $inventory $targets @() $a } 'may only move once'
    $a = New-Answer; $a.updates = @($a.updates | Select-Object -Skip 1); Rejects { Resolve-Plan $inventory $targets @() $a } 'Missing update'
    $a = New-Answer; $a.updates += @{ path = $ref.path; id = 'Microsoft.Identity.Client'; to = '90.0.0' }; Rejects { Resolve-Plan $inventory $targets @() $a } 'not offered'
    $low = [ordered]@{}; foreach ($key in $targets.Keys) { $low[$key] = @{ version = '0.0.1' } }
    $a = New-Answer; $a.updates | ForEach-Object { $_.to = '0.0.1' }; Rejects { Resolve-Plan $inventory $low @() $a } 'may only move once'
}

Case 'advisories: missing data blocks, and only new or worse findings count' {
    $url = 'https://github.com/advisories/GHSA-aaaa-bbbb-cccc'
    function Assets($Code, $Message) {
        @{ project = @{ restore = @{ restoreAuditProperties = @{ enableAudit = 'true'; auditMode = 'all' } } }; logs = @(@{ code = $Code; level = 'Warning'; message = $Message }) }
    }
    $moderate = Read-AuditLog p (Assets NU1902 "Package 'X' 1.0.0 has a known moderate severity vulnerability, $url")
    $high = Read-AuditLog p (Assets NU1903 "Package 'X' 1.1.0 has a known high severity vulnerability, $url")
    Check (@(Compare-Audit $moderate $high).Count -eq 1 -and !@(Compare-Audit $high $moderate).Count -and !@(Compare-Audit $high $high).Count) 'Wrong advisory comparison.'
    Check (@(Compare-Audit @{ findings = @() } $moderate).Count -eq 1) 'New finding missed.'
    Rejects { Read-AuditLog p (Assets NU1900 'Error occurred while getting package vulnerability data') } 'Missing advisory data'
    Rejects { Read-AuditLog p @{ project = @{ restore = @{} } } } 'audit did not run'
    $down = Read-AuditLog p (Assets NU1605 'Warning As Error: Detected package downgrade: X.Y from 8.0.2 to 8.0.0. Reference the package directly.')
    Check ($down.downgrades[0].id -ceq 'X.Y' -and $down.downgrades[0].need -ceq '8.0.2') 'Downgrade not read.'
}

Case 'required dependencies use the first fix in the same major' {
    function Get-GitHub { @{ vulnerabilities = @(
        @{ package = @{ ecosystem = 'nuget'; name = 'X' }; vulnerable_version_range = '>= 11.0.0, <= 11.0.0'; first_patched_version = '11.0.1' }
        @{ package = @{ ecosystem = 'nuget'; name = 'X' }; vulnerable_version_range = '>= 10.0.0, <= 10.0.15'; first_patched_version = '10.0.16' }) } }
    $finding = @{ path = $ref.path; id = 'X'; version = '10.0.2'; advisory = 'https://github.com/advisories/GHSA-aaaa-bbbb-cccc' }
    $offers = @(Get-RequiredOffers @($finding) @(@{ path = $ref.path; id = 'X'; need = '10.0.3' }))
    Check ($offers.Count -eq 1 -and $offers[0].to -ceq '10.0.16' -and $offers[0].from -ceq '') 'Wrong offer.'
    $finding.version = '9.0.0'
    Check (!@(Get-RequiredOffers @($finding) @()).Count) 'Offer without a fix.'
}

Case 'project edits change only the planned references' {
    $text = (Read-Project $ref.path).text
    $plan = @{ updates = @([ordered]@{ path = $ref.path; id = $ref.id; from = $ref.current; to = '90.0.0' }); required = @($offer) }
    $new = New-ProjectText $ref.path $text $plan
    $restored = $new.Replace((Get-RefLiteral $ref.id 90.0.0), (Get-RefLiteral $ref.id $ref.current)) -replace "[ \t]*$([regex]::Escape((Get-RefLiteral $offer.id $offer.to)))\r?\n", ''
    Check ($new.Contains((Get-RefLiteral $offer.id $offer.to)) -and $restored -ceq $text) 'Unexpected project change.'
    Rejects { New-ProjectText $ref.path ($text + $text) $plan } 'exactly one match'
    $plan.updates[0].to = '0.0.1'; Rejects { New-ProjectText $ref.path $text $plan } 'Invalid dependency edit'
}

Case 'AI source edits stay exact, in sample code, and keep protections' {
    $path = Get-Sources | Where-Object { [IO.File]::ReadAllText((Resolve-Path $_)) -cmatch '\[Authorize' } | Select-Object -First 1
    $text = [IO.File]::ReadAllText((Resolve-Path $path))
    $line = $text -split "`n" | Where-Object { $_ -cmatch '^\s*public class ' } | Select-Object -First 1
    $try = { param($p, $before, $after) Get-EditedSources @{ edits = @(@{ path = $p; before = $before; after = $after }) } }
    Check ((& $try $path $line "// note`n$line")[$path] -ceq $text.Replace($line, "// note`n$line")) 'Valid edit rejected.'
    Rejects { & $try $ref.path 'net8.0' 'net9.0' } 'Only existing sample sources'
    Rejects { & $try (Git ls-files 'tests/*.cs' | Select-Object -First 1) 'using' 'x' } 'Only existing sample sources'
    Rejects { & $try $path "`n" 'x' } 'exactly one match'
    Rejects { & $try $path $line "#pragma warning disable`n$line" } 'may not add suppressions'
    $authorize = [regex]::Match($text, '.*\[Authorize.*\n.*').Value
    Rejects { & $try $path $authorize ($authorize -replace '\[Authorize[^\]]*\]', '') } 'may not remove authorization'
}

Case 'compiler output becomes comparable diagnostics' {
    $root = $PWD.Path.Replace('\', '/')
    $line = "$root/a/Program.cs(12,34): error CS1061: 'X' does not contain 'Y' [$root/a/a.csproj]"
    $found = @(Read-Diagnostics @($line, $line, '  noise', "$root/a/a.csproj : warning NU1903: advisory"))
    Check ($found.Count -eq 1 -and $found[0].path -ceq 'a/Program.cs' -and $found[0].line -eq 12 -and $found[0].message -ceq "'X' does not contain 'Y'") 'Wrong diagnostics.'
}

Case 'only the two authorized repositories, their Apps and the current default branch' {
    Assert-Target $Upstream $false
    Assert-Target $TestFork $true
    Rejects { Assert-Target $TestFork $false } 'not authorized'
    Rejects { Assert-Target 'example/active-directory-dotnetcore-daemon-v2' $true } 'not authorized'
    Check ((Get-ExpectedApp $Upstream 'other') -ceq $UpstreamApp -and (Get-ExpectedApp $TestFork 'test-app') -ceq 'test-app') 'Wrong App.'
    Rejects { Get-ExpectedApp $TestFork $UpstreamApp } 'No publisher App'
    Rejects { Get-ExpectedApp $TestFork '' } 'No publisher App'
    function Get-GitHub($Path) {
        if ($Path -like '*/git/ref/*') { return @{ object = @{ sha = $tip } } }
        @{ full_name = $Upstream; fork = $false; default_branch = 'master' }
    }
    $saved = @{}
    foreach ($key in 'GITHUB_REPOSITORY', 'GITHUB_EVENT_NAME', 'GITHUB_REF', 'GITHUB_SHA') { $saved[$key] = [Environment]::GetEnvironmentVariable($key) }
    try {
        $env:GITHUB_REPOSITORY = $Upstream; $env:GITHUB_EVENT_NAME = 'schedule'; $env:GITHUB_REF = 'refs/heads/master'
        $env:GITHUB_SHA = $tip = Git rev-parse HEAD
        Assert-Base
        $tip = 'd' * 40; Rejects { Assert-Base } 'Base moved'
        $env:GITHUB_REF = 'refs/heads/topic'; Rejects { Assert-Base } 'Not the trusted default'
        $env:GITHUB_REF = 'refs/heads/master'; $env:GITHUB_EVENT_NAME = 'pull_request'; Rejects { Assert-Base } 'Not the trusted default'
    } finally { foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key]) } }
}

Case 'the same plan gives the same tree, and the restored packages must match it' {
    $fixture = Join-Path ([IO.Path]::GetTempPath()) "maintenance-$([guid]::NewGuid().ToString('N'))"
    $head = Git rev-parse HEAD
    try {
        Git clone --quiet --no-checkout -c core.longpaths=true -c core.autocrlf=false -- . $fixture
        Push-Location $fixture
        try {
            Git checkout --quiet --detach $head
            $plan = Resolve-Plan $inventory $targets @() (New-Answer)
            $plan.base = $head
            $plan.reason = 'Mention @someone and a ` fence.'
            $plan.advisories = @{ base = 2; candidate = 1 }
            $plan.evidence = @{}
            foreach ($c in Get-Changes $plan) { $plan.evidence["$($c.id)/$($c.to)"] = @{ id = $c.id; version = $c.to; sha512 = 'good'; release = 'r'; source = 's'; package = 'p' } }
            $plan = ConvertFrom-Json -AsHashtable -InputObject (ConvertTo-Compact $plan)
            $tree = Set-Candidate $plan
            Rejects { Set-Candidate $plan } 'exact clean base'
            Reset-Candidate
            Check ((Set-Candidate $plan @{ edits = @() }) -ceq $tree) 'Candidate is not reproducible.'
            $body = New-PullRequestBody $plan @{ reason = ''; edits = @() } $head
            Check ($body.Contains("git checkout $head") -and $body.Contains('## Other Information') -and !$body.Contains('* ...')) 'PR template not filled in.'

            $plan.updates = @($plan.updates[0]); $plan.required = @()
            $key = "$($plan.updates[0].id)/90.0.0"
            $assets = Get-AssetsPath $plan.updates[0].path
            $null = New-Item -ItemType Directory -Force (Split-Path $assets)
            ConvertTo-Compact @{ targets = @{ 'net8.0' = @{ $key = @{} } }; libraries = @{ $key = @{ path = 'obj' } }; packageFolders = @{ "$fixture" = @{} } } | Set-Content $assets
            $null = New-Item -ItemType Directory -Force (Join-Path $fixture 'obj')
            $package = Join-Path $fixture 'obj' "$($plan.updates[0].id).90.0.0.nupkg".ToLowerInvariant()
            [IO.File]::WriteAllText($package, 'package')
            $plan.evidence[$key].sha512 = [Convert]::ToBase64String([Security.Cryptography.SHA512]::HashData([IO.File]::ReadAllBytes($package)))
            Assert-Restored $plan
            [IO.File]::WriteAllText($package, 'changed')
            Rejects { Assert-Restored $plan } 'differs from the verified release'
        } finally { Pop-Location }
    } finally { if (Test-Path -LiteralPath $fixture) { Remove-Item -LiteralPath $fixture -Force -Recurse } }
}
Write-Host "$passed offline cases passed."
