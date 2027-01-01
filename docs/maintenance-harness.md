# Sample CI and dependency maintenance

## What CI checks

Every project targets `net8.0`. [Sample CI](../.github/workflows/sample-ci.yml) runs on each pull request, on its exact head commit.

| Chapter | Direct identity packages | Checked | Not checked |
|---|---|---|---|
| 1 Graph | Microsoft.Identity.Web.GraphServiceClient | Release build | Microsoft Graph call |
| 2 Todo | Microsoft.Identity.Web, .DownstreamApi | Release build; API answers 200, 403 and 401 by role | Token acquisition |
| 3 Key Vault | None, guidance only | Nothing to build | Key Vault access |
| 4 PoP | Microsoft.Identity.Web, .TokenAcquisition, Microsoft.IdentityModel.Protocols.SignedHttpRequest | Release build | Signed HTTP request |
| 5 Managed identity, Graph | Microsoft.Identity.Web.GraphServiceClient | Release build | Managed identity call |
| 6 Managed identity, Todo | Microsoft.Identity.Web, .DownstreamApi | Release build | Managed identity call |

The Todo tests replace only authentication. The sample's own routing, authorization attribute and controller run. Nothing signs in to a tenant, so review authentication behavior before merging a package update.

To run the same checks with the .NET 8 SDK and PowerShell 7:

```powershell
dotnet msbuild buildAllSlns.proj -t:restore,Build
dotnet test tests\TodoApi.Tests -c Release
pwsh -NoProfile -File build\maintenance\Test-Maintenance.ps1
```

## Automated updates

[Identity package maintenance](../.github/workflows/maintenance-update.yml) runs every Monday and on demand from the default branch. When a newer stable MSAL or Microsoft.Identity.Web release is available, AI plans the update and repairs source breaks, independent checks validate it, and a GitHub App opens one pull request for review. It never merges.

See [how it works, its limits and the one-time setup](../build/maintenance/README.md).
