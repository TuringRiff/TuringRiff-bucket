# TuringRiff-bucket

[![CI Tests](https://github.com/TuringRiff/TuringRiff-bucket/actions/workflows/ci.yml/badge.svg)](https://github.com/TuringRiff/TuringRiff-bucket/actions/workflows/ci.yml)
[![Excavator](https://github.com/TuringRiff/TuringRiff-bucket/actions/workflows/excavator.yml/badge.svg)](https://github.com/TuringRiff/TuringRiff-bucket/actions/workflows/excavator.yml)
[![Checkver Health](https://github.com/TuringRiff/TuringRiff-bucket/actions/workflows/checkver-health.yml/badge.svg)](https://github.com/TuringRiff/TuringRiff-bucket/actions/workflows/checkver-health.yml)

这是个人的 [Scoop](https://scoop.sh) 软件仓库，收录自定义的或官方仓库中没有的 Windows 应用与工具。

[English README](README.md)

## 使用方法

添加仓库：

```powershell
scoop bucket add TuringRiff-bucket https://github.com/TuringRiff/TuringRiff-bucket.git
```

安装应用：

```powershell
scoop install TuringRiff-bucket/<应用名称>
```

## 维护

清单由 [Excavator](.github/workflows/excavator.yml) 自动更新，并由 [Checkver Health](.github/workflows/checkver-health.yml) 每日巡检。自动告警使用独立标签，由对应工作流各自管理开闭生命周期：

- `manifest-outdated`：Excavator 运行后仍滞后于上游，或 `checkver` 无法检查的清单。
- `excavator-failure`：`Excavate` 任务硬失败。
- `detect-failure`：Excavator 之后的 `detect-outdated` 漂移检测任务失败。
- `checkver-failure`：每日 `checkver-health` 巡检错误或下载地址失效。
- `deps-stale`：`ScoopInstaller/GithubActions` 固定的提交落后于上游 `main`。

本地检查（需已安装 Scoop）：

```powershell
.\bin\lint.ps1                  # 校验清单格式、字段顺序与内嵌脚本
.\bin\test.ps1                  # 运行 Scoop 仓库测试与辅助脚本单元测试（需 Pester 5 + BuildHelpers）
.\bin\checkver.ps1 -SkipUpdated # 全部最新时应无输出
.\bin\detect-outdated.ps1       # 与定时任务相同的滞后报告（默认输出至 $env:TEMP）
.\bin\checkver-health.ps1       # checkver + 下载地址实测（设置 GITHUB_TOKEN 以避免限流）
```

## 贡献

欢迎提交 Pull Request 添加或更新清单。

## 许可证

基于 [Unlicense](LICENSE) 发布至公共领域。
