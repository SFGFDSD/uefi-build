# UEFI Browser：Windows 10/11 运行指南

> 实验性软件（上游自述）。不要在里面登录重要账号或处理敏感数据。
> 本指南里的 Windows 步骤没有在真实 Windows 机器上测试过。

## 1. 准备

1. 安装 QEMU（任选一种）
   - `winget install SoftwareFreedomConservancy.QEMU`
   - 从 https://qemu.weilnetz.de/w64/ 下载安装包（QEMU 官网下载页指向这里）
   - 建议用 11.x。安装到默认目录 `C:\Program Files\qemu` 即可，无需改 PATH。
2. 硬件加速（仅 `start-whpx.bat` 需要）
   - BIOS 里开启 Intel VT-x 或 AMD-V。
   - “启用或关闭 Windows 功能”里勾选 **Windows 虚拟机监控程序平台**，重启。
   - 或在管理员 PowerShell 执行：
     `Enable-WindowsOptionalFeature -Online -FeatureName HypervisorPlatform -All`
3. 内存：虚拟机占 4 GB，电脑建议 8 GB 以上。
4. 把 zip **完整解压**到普通目录（建议纯英文路径）。

## 2. 校验

```powershell
Get-FileHash .\uefi-browser-win-bundle.zip -Algorithm SHA256
```
与 zip 旁边的 `SHA256SUMS.txt` 对比。包内各文件的哈希见包内 `SHA256SUMS.txt`。
注意：运行后 `profile-disk.img` 和 `OVMF_VARS_4M.fd` 会被写入，哈希改变是正常的。

## 3. 运行

- 先双击 `start-whpx.bat`（快）。
- 黑屏超过 1 分钟、闪退或报 WHPX 错误，改双击 `start-tcg.bat`（纯模拟，明显更慢，首屏可能要几分钟）。
- 声卡报错：在命令行执行 `start-tcg.bat noaudio`。设备仍在，只是静音。
- WHPX 默认带 `kernel-irqchip=off`（兼容性取向，未实测）。想试默认中断控制器：
  `set "QEMU_ACCEL_ARGS=whpx"` 后运行 `start-whpx.bat`。
- SDL 窗口异常时：`set "QEMU_DISPLAY=gtk"`。

### 开机正常表现

1. OVMF 固件画面。
2. `UEFI BROWSER POST`：逐项显示 `[PASS]`（看门狗、CPU、内存、驱动、ELF 校验等）。
3. `POST complete. Starting UEFI BROWSER...`
4. 空白页加地址栏（默认不访问任何网站）。

默认至少需要 2 个 vCPU（脚本给 4 个），不要改成 1。

## 4. 快捷键（来自上游 README）

| 操作 | 按键 |
| --- | --- |
| 地址栏 | `Ctrl+L` 或点击地址栏；回车访问，省略协议默认 HTTPS；`Esc` 返回页面 |
| 标签页 | 最多 4 个，用鼠标点顶部标签栏；`target=_blank` 链接自动开新标签 |
| DevTools | 地址栏旁的 DevTools 按钮，或 `F10` / `Ctrl+Shift+I`；面板内 `F8` 继续、`F10` 单步 |
| 进程监视器 | `Shift+Esc`（可结束卡死的渲染器） |
| 韩文输入 | `F9` 切换 |
| 页面滚动 | `PageDown`、`Ctrl+Home` |
| 退出浏览器 | `F12`，然后按任意键返回固件 |
| 释放鼠标 | `Ctrl+Alt+G`（QEMU 快捷键） |
| 内置页面 | `about:blank`、`about:settings`、`about:version` |

不支持：`Ctrl+单击`、剪贴板、中文输入法（内置的是日文和韩文输入）。地址栏不是搜索框。

## 5. 排错

用记事本打开 `serial.log`，从下往上看。

| 现象 | 处理 |
| --- | --- |
| 窗口黑屏，`serial.log` 为空 | 固件没起来。换 `start-tcg.bat`；确认两个 OVMF 文件哈希正确 |
| 停在固件菜单或 UEFI Shell | 没找到启动盘。确认 `profile-disk.img` 完整 |
| 红字 `[FAIL] ... status ...` | POST 某项失败，记下项目名和状态码，按任意键退出 |
| 日志含 `Exception Type` 或 `RENDERER: stopped` | 崩溃。重启；仍复现就换 TCG，附日志反馈上游 |
| `WHPX: Unexpected VP exit code 4` | QEMU 的 WHPX 问题，改用 TCG 或升级 QEMU |
| HTTPS 地址栏变红 | 检查网络和 Windows 时间；确认 `cacerts.esl` 在；VPN/代理下 NAT 可能受影响 |
| 设置混乱、启动异常 | 删除 `OVMF_VARS_4M.fd`，下次启动会从模板重建 |
| 想清空 localStorage 等 | 重新解压出一份新的 `profile-disk.img` |

证书说明：`cacerts.esl` 由仓库的 `trust/mozilla-ca.pem` 转成 EFI 签名列表格式。
直接换成 `.pem` / `.crt` 文件不会生效。
