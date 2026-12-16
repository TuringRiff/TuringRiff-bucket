# TuringRiff-bucket

[![CI Tests](https://github.com/TuringRiff/TuringRiff-bucket/actions/workflows/ci.yml/badge.svg)](https://github.com/TuringRiff/TuringRiff-bucket/actions/workflows/ci.yml)
[![Excavator](https://github.com/TuringRiff/TuringRiff-bucket/actions/workflows/excavator.yml/badge.svg)](https://github.com/TuringRiff/TuringRiff-bucket/actions/workflows/excavator.yml)
[![Checkver Health](https://github.com/TuringRiff/TuringRiff-bucket/actions/workflows/checkver-health.yml/badge.svg)](https://github.com/TuringRiff/TuringRiff-bucket/actions/workflows/checkver-health.yml)

A personal [Scoop](https://scoop.sh) bucket for custom or hard-to-find Windows applications and tools.

[中文说明](README-zh.md)

## Usage

Add the bucket:

```powershell
scoop bucket add TuringRiff-bucket https://github.com/TuringRiff/TuringRiff-bucket.git
```

Install an app:

```powershell
scoop install TuringRiff-bucket/<app-name>
```

## Maintenance

Manifests are kept up to date by [Excavator](.github/workflows/excavator.yml) and verified daily by [Checkver Health](.github/workflows/checkver-health.yml). Automated issue tracking uses dedicated labels so each workflow manages its own lifecycle:

- `manifest-outdated`: manifests lagging upstream or failing `checkver` after Excavator runs.
- `excavator-failure`: hard failures in the `Excavate` job.
- `detect-failure`: failures in the post-Excavator `detect-outdated` job.
- `checkver-failure`: daily `checkver-health` errors or dead download URLs.
- `deps-stale`: `ScoopInstaller/GithubActions` pinned commit is behind upstream `main`.

Local checks (requires Scoop):

```powershell
.\bin\lint.ps1                  # validate manifest formatting, ordering and embedded scripts
.\bin\test.ps1                  # run Scoop bucket tests and helper unit tests (requires Pester 5 + BuildHelpers)
.\bin\checkver.ps1 -SkipUpdated # should print nothing if all apps are current
.\bin\detect-outdated.ps1       # same drift report the scheduled job uses (writes report to $env:TEMP)
.\bin\checkver-health.ps1       # checkver + live URL validation (set GITHUB_TOKEN to avoid rate limits)
```

## Contributing

Contributions are welcome. Submit a pull request to add or update a manifest.

## License

Released into the public domain under the [Unlicense](LICENSE).
