# P4-IOS-04 Networking：中间件链、请求签名、App Attest 断言、JobStreamClient、证书固定配置

## 目标
实现 `Networking` 包（01 §8），让生成的 API 客户端可以带上版本、令牌、签名与设备证明调用后端，并实现任务事件流的 WebSocket 客户端。

## 依据
- 手册：playbook §6.6（P4-IOS-04）
- 架构：01 §8.1–§8.3、§15.2、§24.3（`DeviceAttesting`）；02 §10.2（Attest clientData）、§10.3（签名）、§4.3（WS）
- 契约：`packages/contracts/vectors/request-signature.json`（与服务端共用的签名黄金向量）；`openapi.yaml`（签名与证明头是接口参数）
- 服务端对照：P2-SRV-06（签名）、P2-SRV-07（Attest）、P3-SRV-02（WS，`hello` 签名串 Q1）

## 交付物
- `Networking/Sources/Networking/`：
  - `RequestSigner`：规范化查询串、待签串、HMAC 签名、nonce
  - `Middlewares`：ClientVersion → Auth（单飞刷新后重放一次）→ Signing → Attest → Retry → Problem；`MiddlewareChain.make`
  - `Session`：`SessionProviding`、`DeviceAttesting`、`RefreshCoordinator`
  - `APIError`：problem+json 的 code、traceId、resetAt、Retry-After
  - `JobStreamClient`：签名的 `hello`、订阅与 `resume`、退避重连、`reconnect`、按 seq 去重、上行 progress / seek / cancel；`URLSessionWebSocket`
  - `RegionEndpoint`：从 Info.plist 读取
- `Config/Pins.xcconfig`（主备公钥占位，Staging / Release 引入）
- 依赖：`swift-openapi-runtime`、`swift-http-types` 与 APIClient 同一版本线（05 §4.5 已登记的 swift-openapi 三件套），不另写 ADR

## 验收标准（助手起草，2026-12-01；负责人确认前视为草案）
1. 签名：与服务端共用的 6 条黄金向量逐条一致（规范化查询串、待签串、签名）；向量读取失败时用例失败而不是 0 条 —— 单元测试
2. 中间件：
   - 只给带 `X-Sig` 的请求签名，服务端算法可验证
   - App Attest 的 clientData 为 `METHOD|PATH|hex(SHA256(body))|X-Ts`，与签名共用 X-Ts
   - 并发 5 个请求遇到 `AUTH_EXPIRED` 只刷新一次，并各自用新令牌重放
   - problem+json 转为 `APIError`；匿名接口不带令牌
   —— 单元测试
3. `JobStreamClient`：hello 带正确签名后再订阅；按 seq 去重；断线退避（0.5 s 起翻倍，上限 15 s）后对未完成任务发 `resume(lastSeq)`；`reconnect` 按 afterMs 等待；订阅方释放流即退订 —— 单元测试（假 WebSocket）
4. `make lint`、`make test` 通过；Networking 的测试连续运行 3 次稳定 —— 命令输出

## 范围外
- App Attest 的真实实现（`DCAppAttestService`）、会话存储（Keychain `auth/session`）与登录流程：P4-IOS-05（需真机验证 App Attest）
- 与本地后端的端到端联调：P4-IOS-05
- `NSPinnedDomains`：域名与证书确定后（Q3）
- 心跳 ping（20 s）与 40 s 无响应断线、`hello.capabilities`：后续卡（契约尚无 capabilities 字段，见 P3-SRV-02）

## 上下文摘要（助手填写）
填写于 2026-12-01，在负责人 `/goal` 授权下自行推进。本卡叠在 `feat/p4-ios-03` 上（构建配置依赖其中的签名与 Vendor 改动），在独立 worktree 中开发，没有改动负责人当前检出的分支。

- 01 §8.2 定义了 7 个中间件的顺序。swift-openapi-runtime 中数组第一个在最外层，所以 Problem 在最内层，AUTH_EXPIRED 以 `APIError` 抛到 Auth。
- `openapi.yaml` 把 `X-Ts`、`X-Nonce`、`X-Sig`、`X-Attest-*`、`Idempotency-Key` 都定义为接口的必填头。

## 计划（助手填写）
- **按契约头决定处理**：请求带 `X-Sig` 就签名，带 `X-Attest-Assertion` 就取断言。调用方对这些头传占位值，由中间件改写；哪些接口要签名完全由契约决定，不在客户端另维护一份列表。
- **请求体**：最多缓冲 1 MiB，用于签名、断言与重放。
- **测试**：中间件用与 runtime 相同的串联方式驱动；WebSocket 用脚本化的假连接。

## 风险与问题（助手填写）
- **Q1 签名头作为接口参数**：契约把 `X-Sig` 等定义为必填参数，调用方要传占位值。也可以在契约中改为由安全方案描述，但那属于契约变更，影响服务端与 OpenAPI 测试。默认保持现状。
- **Q2 IdempotencyMiddleware**：01 §8.2 第 5 个中间件不需要：`Idempotency-Key` 是 `createJob` 的必填参数，调用方必须传入（来自队列项，重试复用）。
- **Q3 证书固定**：`Pins.xcconfig` 只有占位。域名与证书确定前无法写 `NSPinnedDomains`；在那之前预发与生产构建都不能发布，这一项列入 P11 发布清单。
- **Q4 空闲断开**：01 §8.3 写「所有任务结束且空闲 30 s」后断开；目前在最后一个订阅释放时立即断开，下一次订阅重新连接。
- **R1 重试**：只重试 GET 的网络错误，最多 2 次；POST /jobs 由上层用同一幂等键重试。

## 交接记录（会话结束时填写）
**2026-12-01 · AC1–AC4 已在本机验证（Xcode 27.2，iOS 27.2 模拟器）**
- Networking 包测试 16 条：黄金向量 6 条加读取检查、中间件 5 条、JobStreamClient 6 条、区域端点 1 条；宿主机 `swift test` 连续 3 次通过
- `make test`：`** TEST SUCCEEDED **`（59 条 Swift Testing 用例与 UI 冒烟；快照 66 张不变）
- `make lint`：`0/64 files require formatting`，SwiftLint 无输出
- **下一步**：P4-IOS-05（登录流程：介绍页、欢迎页、Sign in with Apple、邮箱验证码，对接本地后端）
