# 导出数据第二版（设计）

第一版（docs/crates.md）只存语法树：下游每次编译都要从这些树重建 std 的模块树和定义，解析条目里的路径，收集签名。按 crate 分进程编（docs/build-graph.md）以后，每个编译进程都要做一遍，每个测试程序也要做一遍。

## 现在每次为 std 重复做的事

本机实测（2026-12-02，macOS arm64，std 已在缓存，机器有负载，数字有波动）：

| 步骤 | 空 main | `tests/run/json.navi` | 编一个一行的 crate（子进程） |
|---|---|---|---|
| 读导出数据，建模块树和定义 | 约 55 ms | ↓ 合计 | ↓ 合计 |
| 解析导入、展开宏 | 1 ms | | |
| 条目里的路径（含 std 的签名、保留的函数体） | 约 40 ms | 合计 491 ms（等派生宏的进程占了一半） | 合计 73 ms |
| 收集签名 | 30～50 ms | 46 ms | 32 ms |
| 读 std 的目标文件（14 MB） | 27 ms（链接要用） | 27 ms | 27 ms（只为拿逃逸摘要） |
| MIR：为 std 的泛型和 `#[inline]` 函数建 MIR | 33 ms（1360 个函数，用到的 179 个） | 44 ms | 约 30 ms |
| MIR：对它们做逃逸分析 | 29 ms | 90 ms 里的一部分 | 约 30 ms |

一个程序为 std 固定要花 0.2 秒左右（CPU 是它的 2～3 倍），CI 的机器还要慢 2～3 倍。`tests/run` 一轮要编约 300 个程序。

## Go 的做法，为什么不能照搬

Go 的导出数据存的是类型检查之后的结果：类型、签名、方法集，泛型和可内联函数的函数体（unified IR）。下游不再读源码，不再检查，直接用。

我们的前端里，定义（`resolve::Def`）指向语法树节点，签名、属性、函数体都是需要时从语法树算出来的（`types::collect` 按定义号缓存）。照 Go 只存类型，就得先把前端和语法树解开，等于重写前端。所以第二版**仍存语法树**，另外把**从语法树算出来、每次都一样的结果**存进去，下游读进来直接用，不再算。

## 第二版存什么

1. **名字解析的结果**（`resolve::Info` 里属于这个 crate 的部分）：
   - 定义表：每个定义的种类、名字、父定义、所在模块、可见性、对应的语法树节点（按节点号：第一版的节点号按文件预留区间，读回来是同一个）、`#[link]` 等。
   - 模块树和每个模块的绑定（含 `use` 引入的、glob 的）。
   - 条目里的路径解析结果（`paths` 等表里键是这个 crate 的节点的项）。
   - 定义号：std 总是第一个读入，它的定义号在每个程序里都一样。其他 crate 按"本 crate 的第几个定义"存，读入时加上起始号。
2. **收集的结果**（`types::collect::Info` 里这个 crate 的定义的项）：ADT、函数签名、trait、impl、关联类型、常量、类型别名、`impls_of`、lang 项。类型按结构编码（引用定义用上面的定义号，类型参数按所属定义和序号），读入时在下游的 `Ctx` 里重新驻留。
3. **逃逸摘要和阻塞信息放在 `.lib` 的开头**（前面是它们的长度）：编依赖的子进程只读这一段，不用读整个目标文件。

函数体照旧：保留的（泛型、`#[inline]`、const fn 等）仍是语法树，用到时才检查。

读入方式不变：`.lib`、`.navih` 都在缓存里时，用导出数据代替源码。名字解析和收集遇到读进来的 crate，直接填表，跳过对它的那些步骤。

## 不在这一版里的

- **MIR 用到才建**：现在从运行时的根函数出发，顺着 `#[inline]` 函数、泛型函数，再经 trait 方法扩散到所有 impl，为 std 建了上千个函数的 MIR 并做逃逸分析，大部分用不到（空 main 建了 1360 个，用到 179 个）。改成单态化需要时才建，是编译器内部的改动，和导出数据的格式无关，单独做（下面第 4 步）。
- **存 MIR**（Go 的 unified IR 那样存检查过的函数体）：要序列化 MIR 和整套类型，代价大，等上面几步量过收益再定。

## 正确性

- 编解码：`navi navih-check` 扩展到新的部分：编码再解码，逐项相同。
- 和从源码读的结果相同：std 的每个定义的签名（`types-dump` 的输出）、名字解析的结果，从源码读和从导出数据读逐项相同，作为测试。
- 产物相同：std 从源码读和从缓存读编出的程序逐字节相同（现有的测试 "the same program with std from source and from the cache"）；stage2 == stage3。
- 格式版本号改成 `navih5`，旧缓存自动失效。

## 量过之后（2026-12-02）

空 main 编译一次的账（毫秒，空闲的机器）：读导出数据 8（另有算缓存键 18：哈希 std 的 5.9 MB 源码；原来算了两遍，已改成一遍），名字解析 37（其中约七成是 std 保留的函数体：实验跳过它们是 13），收集签名 30，读 std 的目标文件 26（链接要用），MIR 为 std 建函数 35、逃逸分析 28、外部摘要 8，链接 22。第 2、3 步各只能省二三十毫秒（一个程序 0.3 秒里的约 10%），解码还要吃掉一部分，用户选了**先不做第 2、3 步**，先做第 4 步（省得最多）和缓存键改用 CPU 的 SHA 指令（约 18 → 3 ms）。第 2 步若以后做，备选做法是"std 的函数体用到时才解析"（不改格式；要先把局部变量的编号改成每个函数体自己的范围、结果表在并发时加锁）。

## 分步计划

1. **逃逸摘要放在 `.lib` 开头**：子进程只读开头。（2026-12-02 完成：格式 `navilib4`；子进程读 std 的摘要 27 ms → 4 ms。）
2. **名字解析的结果**：写和读；读进来的 crate 跳过建定义、解析导入和条目里的路径。测试：名字解析的结果和从源码读的逐项相同；`tests/run` 全过；自举定点。（2026-12-17 完成：格式 `navih6`，`compiler/src/navih_res.navi`；跳过 `resolve::load` / `imports` / `macros` / `body::resolve`；`resolve` 总耗时 214 → 92 ms。）
3. **收集的结果**：写和读，类型重新驻留。测试：std 每个定义的签名和从源码读的相同；同上。（2026-12-17 完成：`compiler/src/navih_types.navi`，按后序 DAG 编码 `Type` 并在下游 `Ctx` 中重新驻留；`navi navih-check` 校验 868 文件、18,722 条签名 0 差异；`types` 耗时 282 → 134 ms；同时并行化 `libcache::key`（206 → 59 ms）、优化并后台预读 `libcache::decode`（291 → 0 ms，与前端重叠），单个测试文件热缓存编译从约 1335 ms 降至约 657 ms（提速 >2×）；`warm_cold_std_determinism` 逐字节一致，`stage2 == stage3` 不动点通过。）
4. **MIR 用到才建**：std 的泛型和 `#[inline]` 函数在单态化或内联需要时才建，逃逸分析只做建了的。测试：产物逐字节相同；空 main 建的函数数（`-d monostat`）降到用到的那些。（2026-12-02 完成。扩散的源头是 trait 方法：引用一个 trait 方法，就把所有 impl 里的同名方法当作可达（`Clone::clone` 401 个 impl，`Debug::fmt` 282 个，`Iterator::next` 126 个……），std 里带泛型的那些每个程序都要建一遍。现在 `build_reachable` 不再加进别的 crate（从导出数据读入的）里带泛型的 impl 方法，由单态化在具体类型上调用到时建（`Program::func`）。为了和提前建的结果一样：单态化中途建出的函数先清理一遍（内联按清理后的大小判断）；遇到别的 crate 的 `#[inline]` 函数，当场建它的模板；遇到直接调用的不带泛型的函数（关联常量的初始化等）和引用的静态变量、常量，也当场建，都在优化之前。结果：空 main 的 MIR 从 1360 个函数降到 79 个（建 MIR 38 → 3 ms，逃逸分析 28 → 3 ms）；编译器和 `json` 等测试程序和原来逐字节相同；`-d mircheck` 下 `tests/run` 没有优化之后才建的函数；`tests/run`（std 在缓存里）28.5 → 24.3 秒。）
5. **量收益与按需惰性加载（2026-12-17）**：在 `navih8` 中进一步落地两项优化：
   - **Cargo/Go 风格 stat 索引缓存（`kstat1` + `cid-*`）**：`compiler/src/libcache.navi` 缓存 crate 源码树每个文件的 `(exists, size, mtime_secs, mtime_nanos)` 并行做 `stat` 校验（带 `mtime + 1s < now` 粗粒度时钟保护），命中时跳过全部源码读盘与 SHA-256；`compiler/src/cache.navi` 同时 stat 缓存 `compiler_id_now()` 并直接记录文件哈希而非复制源码字节；同时修复 `std::fs::read` / `io::default_read_to_end` 零填充开销。`keys` 耗时从 ~110 ms 降至 **9–11 ms**，`export data` 读入从 ~450 ms 降至 **24 ms**。
   - **按需惰性加载 `std.navih`（AST + resolve 表 + `navih_types`）**：`navih8` 将每文件行号表与 AST 分块、将 `navih_res` 的 Phase 3 解析表按文件分片、`Def.flags` 缓存 19 项常用属性标志、并通过线程安全的 `LazyOverlay` 保障并发 MIR/类型检查零竞态；`navih_types` 对 `Type` DAG、函数 `Generics` 与 `FnSig` 建立索引并按需解码（`navih-check` / `navi lsp` 仍走全量模式）。`resolve` 降至 **18 ms**，`types` 从 ~380 ms 降至 **65 ms**，`tests/test/basics.navi` 等单测文件总耗时从 ~3.0s 降至 **~0.51–0.54s**（提速 **5–6×**）；`navih-check`（919 文件、18,723 签名 `0 differ`）、`warm_cold_std_determinism`（冷/热/`-a` 逐字节一致）与 `stage2 == stage3` 三阶段自举不动点全部通过。
6. **预索引零拷贝 `navilib6` + 超级惰性 `navih9`（2026-12-17）**：
   - **预切分零拷贝 `.lib` 与按需合并（`navilib6` + `merge::cut_lazy`）**：`compiler/src/libcache.navi` 在写库缓存时即按 atom 切分好节内容、符号（带 `orig_idx`）、重定位、`ftab`、`lines`/`funcs`/`frames` 调试信息、预计算 `local_def` 与 FNV-1a 排序 `def_index`；读库（`decode_lazy`）仅在原始字节缓冲上做零拷贝偏移索引，不分配任何名称 `String`、不建全局 `HashMap`；`compiler/src/merge.navi` 仅对可达 live atom 驻留名字并按原顺序拷贝对应切片。`link` 阶段从 **~180 ms 降至 35–37 ms（提速 ~5×）**。
   - **超级惰性 `navih_types` 与借用检查预计算（`navih9`）**：将 `synth_defs`（固定预留 ID 区间以保证确定性）、`AdtInfo`、`ImplInfo`（按 trait / `impl_key_u64` 分组索引）、结构体/枚举/impl 的 `Generics` 全部改为按需解码；同时在编码期预计算 `variances`、`static_traits`、`dst_newtypes` 以及 `Drop`/`#[may_dangle]` 表（`Info::has_drop_impl` O(1) 查询），并在 `coherence::check_overlap` 中 O(1) 跳过纯 std trait、`collect` 中跳过预加载 `DEF_IMPL` 的 `children` 构造。`types` 从 **64 ms 降至 22 ms（2.9×）**，`borrowck` 从 **23 ms 降至 4 ms（5.8×）**，`tests/test/basics.navi` 总编译耗时从 ~420 ms 降至 **~203 ms**（端到端提速 **>2×**）；`navih-check`（919 文件、18,723 签名 `0 differ`）、`warm_cold_std_determinism` 与 `stage2 == stage3` 不动点全部通过。
7. **`.navih` 序列化预单态化 MIR（`navih11`，2026-12-17）**：
   - 新增 `compiler/src/navih_mir.navi`，复用 `navih_types` 的 `TypesEnc` / `LazyTypes` 共享 `Type` DAG、跨 crate `DefRef` 与 `synth_defs`（确保 `impl Trait` 合成类型参数 `DefId` 与 `Generics` 严格一致），在 `compile_alone` 完成 `simplify` 后、`monomorphize` 前将保留体（泛型、`#[inline]`、`async fn` / `impl Trait`、常量与可求值短函数）的完整 `Func` 集群（含嵌套闭包、协程状态机、`coroutine_drop`、`async_once`、promoted 常量、`closure_envs` 以及不透明返回类型 `hidden`）按 `DefId` 偏移索引写入 `.navih`。
   - 跨 crate 的闭包/协程 `closure_id` 统一按所属 crate 的相对 AST 节点 ID 编码并在下游按目标 `Preloaded.base_id` 重映射；文件位置通过 `navih::file_with_lines` 仅解码行号表（零 AST 解码）以保留精确行列号。
   - 下游在 `mir::build_reachable`、`Program::func`、`Program::eval_template` 与 `Info::hidden_of` 中按需直接解码 MIR，彻底跳过 `ensure_loaded`、`check_lazily`、`elaborate` 与 `coroutine::transform`：`tests/test/http2.navi` 的 `mir: build` 从 **1,250 ms 降至 253 ms（4.9×）**，`http2_abuse.navi` 从 **845 ms 降至 141 ms（6.0×）**，`http.navi` 从 **1,390 ms 降至 501 ms（2.8×）**。
