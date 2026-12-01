# NetworkSwitch for macOS 1.1.0

基于主分支 `9b1faeb`（Windows v2.4.0）的自定义旁路由更新，扩展已有原生 macOS 应用。支持 macOS 13+，Apple 芯片与 Intel 共用 Universal ZIP。

- 新增旁路由 IPv4 输入和保存；首次默认 192.168.1.192。
- 按所选 DHCP 网卡的实际掩码校验同一子网，支持不同网段及非 /24 子网。
- 拒绝非法、网络、广播、本机、回环、链路本地和多播地址。
- 开启时两条 IPv4 /1 路由和 DNS 使用保存的地址；取消 TCP 80 管理页面检查，保留 DNS 检查。
- 开启期间锁定 IP 编辑；修改未保存时不会使用旧值开启。
- Schema 2 恢复记录保存实际网关，恢复无需读取用户偏好；兼容旧版 Schema 1。
- 保留 DHCP、IPv6、原默认网关、原 DNS/路由备份、失败回滚、菜单栏和每 15 秒只读检查。

## 验证

应用提交：`d9e038926a2e448a2582c6e1798308cd768ee000`。

[GitHub Actions 构建](https://github.com/ziwuxin1/NetworkSwitch/actions/runs/46593692612)成功：arm64 与 x86_64 编译、96 项模拟检查、Universal 架构检查、ad-hoc 签名完整性验证、Info.plist 检查、真实 macOS 只读网卡枚举和 AppKit 窗口预览。模拟检查包括自定义地址、子网边界、旧备份升级、回滚失败后重试和外部 DNS 冲突。

下载 ZIP SHA-256：`744275fcd5866a27794eb20dbfa5b13e5cc2c8a114b385460750502673f35a47`。

尚未进行实际家庭网络切换、睡眠唤醒或重启验证。应用使用 ad-hoc 签名，未做 Apple Developer ID 签名或公证。首次打开如被拦截，可在系统设置 → 隐私与安全性中允许打开。

## 升级

解压后将 NetworkSwitch.app 放到应用程序文件夹，选择网卡，填写 IP → 保存 IP → 切到旁路由。先验证开启、网页/NAS 和恢复，再测试重启。新配置开启后使用 1.1.0 或后续兼容版本恢复，不要降级至 1.0.0。
