# utls-fetcher（libfetcher.so 的 Go 源码）

用途：为门禁 CDN 的指纹直拉通道提供 TLS 指纹伪装能力。`main.go` 用
bogdanfinn/tls-client（uTLS，Chrome_152 画像）实现 `Fetch` / `FetchToFile`
两个 C 导出函数，编译为 `libfetcher.so` 后由应用内的 NAPI 桥
（`entry/src/main/cpp/utls_probe_bridge.cpp`）以 dlopen 方式调用。

仓库内位置：编译产物放在 `entry/libs/arm64-v8a/libfetcher.so`，随仓一同发布。

重编方式：运行同目录的 `build.sh`（buildmode=c-shared、目标
openharmony/arm64）。需要：

- ohos-go 工具链（star4277/ohos-go，脚本默认找 `$OHOS_GO` 或
  `$HOME/workspace/utls-smoke/toolchain/ohos-go-1.26.5`，按本机布局调整）；
- DevEco SDK 的 native clang（`$DEVECO_SDK_HOME/default/openharmony/native`）。

脚本在源码旁产出 `libfetcher.so`；其末尾的拷贝步骤是原开发机的测试应用
路径，正式构建时把产物复制到本仓库 `entry/libs/arm64-v8a/` 即可。
