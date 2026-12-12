# 阶段 G：lib/std2 其余模块（2026-12-12，用户确认）

用户的决定（2026-12-12）：
- 先补 **GAT（泛型关联类型）** 和 **async 闭包**（`async || {}`、`AsyncFn`/`AsyncFnMut`/`AsyncFnOnce`），再推进 G 的模块移植；
- **`#[repr(...)]`** 顺手在 G1 一并实现；
- **`std::serde`** 照 Rust `serde` 做完整的 `Deserialize<'de>` 与 `DeserializeOwned`，支持 `&'de str` 零拷贝反序列化；
- **`std::cli`** 的 builder 改为 clap 4 的消费 `self -> Self`；
- **`std::tls`** 和 **`std::http`** 只提供异步版（与 `std::net`、`std::process` 一致，需要同步时用 `task::block_on`）；
- **`std::http`** 的服务端 handler 按值接收 `Request`（`Request -> Future<Output = Response>`，同 `hyper`/`axum`，支持 `async |req| { ... }` 与 `|req| async move { ... }`）。

docs/ownership.md 的阶段 G。目标：补齐 GAT、async 闭包与 `#[repr(...)]`，把 `lib/std` 里除核心（E）、异步运行时与 IO（F）之外的模块全部移植到 `lib/std2`；`tests/run` 里对应的用例全部改写进 `tests/own/test`，5 个平台通过。

不在 G 里：`std::js`（js-wasm32 的所有权模式未开启）、`std::bench`（`navi bench` 延后）、`gc`/`unique`（已废弃）。

## 1. 范围与模块分类

| 类别 | 模块 | 方向 |
|---|---|---|
| 语言与编译器前置 | GAT、async 闭包、`#[repr(...)]`、`#[asm]`、`TypeInfo` 生命周期、`macro-build`（std2）、`std::build`、`#[register]` | 编译器 + `std2::ops`（`AsyncFn*`） |
| 编码、数据、工具 | `build`、`os`、`base64`、`hex`、`pem`、`hash::{crc32, adler32}`、`rand`、`chrono`、`url`、`regex`、`compress` | 同步（`Url::socket_addrs` 为 `async fn`，走异步 DNS）；对齐对应 crate 的所有权、`Copy`、`Cow`、生命周期 |
| 密码学与证书 | `crypto`（含 14 个 `.s` 汇编文件、`x509` 系统验证器） | 同步；沿用现有算法、常时间实现与汇编 |
| 宏、序列化、格式、日志、CLI | `macros`、`registry`、`serde`、`json`、`csv`、`log`、`cli` | 同步；`serde` 带 `'de` 与派生宏，`cli` 用 `self -> Self` 与派生宏，`log` 用 `Box` 和 `Record<'a>` |
| 异步协议栈 | `tls`、`http`（含 HTTP/1.1、HTTP/2、HPACK、Router） | 只做异步；建在 `std::net` / `AsyncRead`/`AsyncWrite` / `task::spawn` / `time::timeout` 上 |

## 2. 编译器前置（G0–G1）

### G0：GAT 与 async 闭包
1. **GAT（泛型关联类型）**：
   - resolve：关联类型的 `Generics`（生命周期参数、类型参数、const 参数）成为其 `bounds`、`where` 和 impl 里右侧类型的作用域；
   - types：`AssocTypeInfo` 保存 `generics`（含 `where Self: 'a` 等谓词）；`K_PROJ` 的 `Type.args` 保存 GAT 实参；`AssocBinding` 保存绑定实参（`T: Trait<Item<'a> = &'a str>`）；
   - lowering：支持 `T::Item<'a>`、`<T as Trait>::Item<'a, U>` 和 trait 约束里的 `Item<'a> = ...`；检查参数个数、种类与 `where` 约束；
   - solve / normalize / mono：规范化 `K_PROJ` 和单态化代换时连同 GAT 实参一起替换；
   - NLL 借用检查：跟踪 `K_PROJ.args` 里的区域，检查 GAT 的 `where` 子句（如 `Self: 'a`）。
2. **async 闭包（`async || {}`、`async move || {}`）**：
   - 语法与解析：解析 `async [move] |...| [-> T] body`；
   - `std2::ops`：定义 `AsyncFnOnce`、`AsyncFnMut`、`AsyncFn`（`AsyncFnMut` 含 GAT `type CallRefFuture<'a>: Future<Output = Self::Output> where Self: 'a`）；
   - 类型、MIR 与代码生成：照 Rust 1.85 实现捕获借用/移动及返回协程 future；测试覆盖普通/借用/move/泛型 `AsyncFn*` 场景。

### G1：其余编译器补齐
1. **`#[repr(...)]`**：解析与校验 `C`、`transparent`、`packed` / `packed(N)`、`align(N)`、`u8`/`u16`/`u32`/`u64`/`u128`/`usize`/`i8`/`i16`/`i32`/`i64`/`i128`/`isize`（枚举判别值），在 `layout.navi` 与代码生成中落实布局（含 unaligned 访问），对未知或冲突组合报错；恢复 Linux x86-64 `epoll_event` 或保留注释。
2. **`#[asm]` 与 `.s` 汇编**：验证所有权语义下 `#[asm]` 的调用约定和链接，移植 `tests/run/asm.navi`。
3. **`TypeInfo` 带生命周期参数**（docs/ownership.md B1 留下的项）：`compiler/src/macros/info.navi` 编码 `Generics.lifetimes`，`std::macros::TypeInfo` 和 `impl_for` 支持带生命周期的类型。
4. **宏宿主程序与 `std::build` / `#[register]`**：验证 `navi macro-build` 在 `NAVI_STD=lib/std2` 下编译运行派生宏；`std::build` 返回 `&'static str` / `Option<&'static str>`；`#[register]` 配合 `std2::registry::Registry<T>`（内部可变 + `Sync`）。

## 3. 同步模块（G2–G4）

- **G2（编码与基础工具）**：`build`、`os`（`os::unix::{fs, process}`、`os::windows::{fs, process}`）、`base64`、`hex`、`pem`、`hash::{crc32, adler32}`、`rand`（`#[thread_local]` 的 `thread_rng`、`WeightedIndex` 用 `Borrow`）、`chrono`（`NaiveDate`/`DateTime`/`TimeDelta` 等 `Copy`）、`url`（`query_pairs` 返回 `(Cow<'_, str>, Cow<'_, str>)`，`socket_addrs` 为 `async fn` 且接受泛型 `F: Fn() -> Option<u16>`）、`regex`（`Match<'t>`/`Captures<'t>` 带 `'t`，`replace*` 返回 `Cow<'t, str>`）、`compress`（同步 `io::Read`/`io::Write`）。
- **G3（密码学）**：`crypto` 全部子模块与 14 个 `.s` 汇编文件、`x509` 系统验证器。
- **G4（宏、序列化、日志、CLI）**：
  - `macros`（不保留旧别名 `std::derive`；`serve_all` 读 stdin）、`registry`；
  - `serde`（完整 `Deserialize<'de>` + `DeserializeOwned` + `#[derive(Serialize, Deserialize)]`）、`json`（`from_str<'a, T: Deserialize<'a>>(&'a str)` 零拷贝借用）、`csv`；
  - `log`（`Record<'a>`、`set_logger(&'static dyn Log)`、`set_boxed_logger(Box<dyn Log>)`、`Target::Pipe(Box<dyn Write + Send>)`）；
  - `cli`（clap 4 风格 `self -> Self` + `#[derive(Parser, Args, Subcommand, ValueEnum)]`）。

## 4. 异步协议栈（G5–G6）

- **G5（`std::tls`）**：只做异步。内部 TLS 1.3 / 1.2 握手与记录状态机对内存缓冲操作，驱动层基于 `S: AsyncRead + AsyncWrite + Unpin`；`TlsStream<S>` 实现 `AsyncRead + AsyncWrite`，`TlsConnector::connect(...).await`、`TlsAcceptor::accept(...).await`、`TlsStream::shutdown().await`；保留 ALPN、客户端证书、session ticket 恢复。
- **G6（`std::http`）**：只做异步。
  - 消息类型：`Method`、`StatusCode`（`Copy`）、`Version`（`Copy`）、`HeaderMap`、`Request`、`Response`；`Body` 持 `Vec<u8>` 或 `Pin<Box<dyn AsyncRead + Send>>` 并实现 `AsyncRead`。
  - 客户端（同 `reqwest`）：`http::get(url).await`、`http::post(url, body).await`、`Client`/`ClientBuilder`/`RequestBuilder::send().await`、`Response::{bytes, text, json}.await`；超时用 `time::timeout`/`timeout_at`；HTTP/1.1 连接池与 HTTP/2 多路复用跑在 `task::spawn` + `sync::aio` 上。
  - 服务端与路由：`Server::bind(addr).await`、`Server::serve<F, Fut>(self, handler: F).await`（`F: Fn(Request) -> Fut + Send + Sync + 'static`，`Fut: Future<Output = Response> + Send + 'static`），`Router::route<F, Fut>(&mut self, pattern: &str, handler: F)`（内部装箱 future）；支持 `async |req| { ... }` 与 `|req| async move { ... }`；`Server::close()` 经 `Arc<Notify>` 唤醒退出；handler panic 用 `catch_unwind` 恢复。

## 5. 实施步骤与验收

| 步骤 | 内容 | 测试（`tests/own/`） |
|---|---|---|
| G0 | GAT + async 闭包（`AsyncFn`/`AsyncFnMut`/`AsyncFnOnce`） | GAT 与 async 闭包的类型/借用/运行测试 |
| G1 | `#[repr(...)]`、`#[asm]` 验证、`TypeInfo` 生命周期、`macro-build`（std2）、`std::build`、`#[register]` | `repr`、`asm`、`build_info`、`registry` |
| G2 | `os`、`base64`、`hex`、`pem`、`hash::{crc32, adler32}`、`rand`、`chrono`、`url`、`regex`、`compress` | `windows_ext`、`codecs`、`rand`、`rand_os`、`chrono`、`chrono_now`、`url`、`regex`、`regex_match`、`compress` |
| G3 | `crypto` 全部子模块与 14 个 `.s` 文件、`x509` | `crypto_aead`、`crypto_ec`、`crypto_ed25519`、`crypto_rsa`、`crypto_sign`、`crypto_x25519`、`crypto_x509` |
| G4 | `macros`、`serde`（带 `'de`）、`json`、`csv`、`log`、`cli`（`self -> Self`） | `derive_api`、`json*`（4）、`csv`、`log_*`（2）、`cli*`（3） |
| G5 | 异步 `tls` | `tls`、`tls_server` |
| G6 | 异步 `http`（HTTP/1.1、HTTP/2、HPACK、Client、Server、Router） | `hpack`、`http`、`http_client_pool`、`http_server_panic`、`http_timeout`、`http2`、`http2_abuse` |
| G7 | 更新 `spec/std-diff.md`、`-d checkstd` 全目标检查、自举与 `tools/test.sh`、CI 5 平台全绿 | 全部通过 |
