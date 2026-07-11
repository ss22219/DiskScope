<div align="center">
  <img src="Resources/AppIcon.svg" width="128" alt="DiskScope logo">
  <h1>DiskScope</h1>
  <p>快速、直观的原生 macOS 磁盘空间分析工具。</p>
</div>

## 功能

- 原生 SwiftUI 界面，无网页套壳
- 直角矩形空间图，快速看出空间占用
- 按实际大小列出文件和文件夹
- 逐层浏览，返回最近目录时使用缓存
- 一键在访达中定位文件或文件夹
- 删除前确认，只移到废纸篓，支持恢复
- 原生 FTS 扫描与受控并发，结果会在扫描中持续更新
- 可随时停止扫描，或直接进入已经显示的目录
- 支持 Apple Silicon 和 Intel Mac

## 安装

前往 [Releases](../../releases/latest) 下载 `DiskScope-0.1.0-universal.dmg`，打开后把 DiskScope 拖入“应用程序”。

当前公开版本采用本地签名，尚未经过 Apple Developer ID 公证。如果系统拦截，请在访达中按住 Control 点击应用，选择“打开”。

系统要求：macOS 14 或更高版本。

扫描整个磁盘时，建议在“系统设置 → 隐私与安全性 → 完全磁盘访问权限”中允许 DiskScope，以便统计受保护的目录。

## 从源码构建

需要 Xcode 及其命令行工具。

```bash
./build.sh
```

应用输出在 `build/DiskScope.app`。创建 DMG 安装包：

```bash
./package.sh
```

## 隐私与安全

DiskScope 不联网、不上传文件信息，也不执行永久删除。删除操作会先确认，并交给 macOS 废纸篓处理。

扫描器会限制并发线程和同时打开的目录数量，并跳过 APFS 重复入口、外接卷和云端占位目录，避免重复扫描与文件句柄耗尽。

## 实现参考

扫描策略参考了 [gdu](https://github.com/dundee/gdu)、[dust](https://github.com/bootandy/dust)、[Diskonaut](https://github.com/imsnif/diskonaut) 和 [GrandPerspective](https://sourceforge.net/projects/grandperspectiv/) 的开源实现思路。

## License

[MIT](LICENSE)
