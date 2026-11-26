# quota-pulse core

平台无关的核心:provider 抽象、通用数据模型、轮询/缓存、配置,以及给桌面(FFI)
和移动端(gomobile)的桥接层。一份核心喂所有平台。详见仓库根 `DESIGN.md`。

## 包结构

| 包 | 职责 |
|---|---|
| `model` | 通用数据模型 `Account` / `AccountPulse` / `Meter`(UI 唯一消费的结构) |
| `config` | 运行配置(JSON,支持 `${ENV}` 与 `"60s"` 时长) |
| `provider` | `Provider` 接口、`AuthScheme` + HTTP 客户端(ETag/304)、工厂注册表 |
| `providers/sub2api` | sub2api 实现:client + DTO + mapper(`UsageInfo` → `[]Meter`) |
| `providers/cliproxy` | CLIProxyAPI 实现:Claude / Codex OAuth 账户及滚动用量窗口 |
| `poller` | 轮询引擎 + 快照存储 + 调度器(省电:弹层/电池/休眠自适应) |
| `app` | 门面 `App`:桥接层与宿主只跟它打交道 |
| `bridge` | gomobile 友好 API(`Engine` + `Delegate`,JSON over 边界) |
| `cmd/libqp` | C-ABI 导出(`-buildmode=c-shared`/`c-archive`,需 `-tags qpcgo`) |
| `cmd/qpctl` | 本地联调用的最小 CLI |

## CLIProxyAPI

将实例的 `type` 设为 `cliproxy`，`base_url` 填服务器根地址（如 `http://localhost:8317`），`api_key` 填管理密钥（示例配置读取 `CLIPROXY_MANAGEMENT_KEY`）。远程连接需在 CLIProxyAPI 启用远程管理。

用量通过 `/v0/management/api-call` 回源读取 Claude / Codex 的配额。已有结果时，被动轮询只读本地缓存。此 provider 不提供用量日志，因此没有小时图和热力图。

## 构建与测试

```bash
# 纯 Go 编译/检查/测试(无需 C 工具链)
go build ./...
go vet ./...
go test ./...

# 本地联调(填写示例中的服务器地址并导出对应的管理密钥)
go run ./cmd/qpctl -config config.example.json -once

# 桌面共享库(Dart FFI 用;需 cgo)
go build -tags qpcgo -buildmode=c-shared -o libqp.dylib ./cmd/libqp   # macOS
go build -tags qpcgo -buildmode=c-shared -o libqp.so    ./cmd/libqp   # Linux

# 移动端绑定(需 gomobile / Xcode / Android NDK)
gomobile bind -target=ios     -o QuotaPulse.xcframework ./bridge
gomobile bind -target=android -o quotapulse.aar         ./bridge
```

## 扩展新平台(one-api / new-api)

1. 新建 `providers/oneapi/`,实现 `provider.Provider`:
   - `client.go`:调其配额端点(如 `/api/token/`),`AuthScheme{Header:"Authorization", Prefix:"Bearer "}`;
     new-api 额外 `Extra{"New-Api-User": id}`。
   - `mapper.go`:把"已用/总额配额"映射成 `Meter{Kind: KindCumulative, Used, Limit, Unit: UnitUSD}`(无 `ResetsAt`)。
   - `Capabilities{HasCumulativeQuota: true, HasRollingWindows: false}`。
   - `init()` 里 `provider.Register("oneapi", New)`。
2. 在 `app/facade.go` 顶部加一行 `_ "…/providers/oneapi"`。
3. **UI 与各平台外壳零改动** —— 它们只消费 `AccountPulse`/`Meter`。
