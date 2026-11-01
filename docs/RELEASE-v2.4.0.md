# Windows v2.4.0 — 自定义旁路由 IP

增加「旁路由 IPv4」输入框和「保存 IP」。设置按电脑保存，首次默认值为 `192.168.1.192`；保存不会改变网络。

按所选网卡的实际 IPv4 前缀检查同一子网，支持非 /24 网段，拒绝本机地址、网络/广播地址和非法 IPv4。保留 DHCP 与原默认网关、路由与 DNS 重启后保持的行为。

启用期间必须先恢复自动才能更改 IP。检查、修复与还原使用恢复记录中的实际网关，即使偏好设置丢失或损坏，仍可恢复。旁路由仍须提供 DNS 服务；去掉对管理页面 80 端口的要求。

兼容旧版恢复记录。自定义 IP 启用后必须使用 v2.4.0 或后续兼容版本还原，旧版仅接受固定地址。此次仅修改 Windows 版。

验证：104 项模拟网络检查和 22 项模拟界面检查通过；编译、模拟预览通过。未进行实际网络切换或重启测试。

## 下载与使用

- [完整包（程序、说明和源码）](https://github.com/ziwuxin1/NetworkSwitch/releases/download/v2.4.0/NetworkSwitch-v2.4.0.zip)
- [独立 EXE](https://github.com/ziwuxin1/NetworkSwitch/releases/download/v2.4.0/NetworkSwitch-Cyber-v2.4.0.exe)
- [SHA-256 校验文件](https://github.com/ziwuxin1/NetworkSwitch/releases/download/v2.4.0/SHA256SUMS.txt)

选择网卡 → 填写旁路由 IPv4 → 保存 IP → 切到旁路由。IP 必须与所选网卡处于同一子网，网卡需使用 DHCP。旧版仍在运行时，请先恢复并退出。
