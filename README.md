# MPSC 無鎖日誌緩衝區：C11、Rust 與 TLA+

以同一個 MPSC 固定容量 ring 協定，對照三個層次：TLA+ 模型、C11 實作、Rust 實作。`bash verify.sh` 會重跑所有檢查。

## 契約

- 兩個 producer、一名 consumer；ring 有 2 個槽位。
- 每筆記錄是 `(uint64_t a, uint64_t b)`；0 也是合法值。
- Producer 以 CAS 取得單調票號 `t`，槽位是 `t % 2`。每個槽位有 atomic 世代 `seq`：空閒世代等於 `t`，寫完後發布為 `t+1`，consumer 讀完歸還為 `t+2`。
- Consumer 只看 `head`，且只在 `seq[head % 2] = head+1` 時讀取。沒有 mutex，也沒有 producer 之間的全域鎖。
- 失敗的 `try_write` 表示 Retry，而不是確定已滿；呼叫端可稍後重試同一筆。失敗的 `try_read` 表示「隊首尚不可讀」，不代表沒有 producer 完成寫入。
- 這是依預約順序交付的共享 ring，不是可跳過停滯 producer 的設計，也不是嚴格 lock-free。

## 關鍵交錯

P1 取得票 0 後暫停；P2 取得票 1、寫完並發布。此時：

```text
head = 0, tail = 2, seq[0] = 0, seq[1] = 2
```

正確的 consumer 不會讀 slot 0，因為 `seq[0] != head+1`。即使 `head < tail`，也不能把「已預約」當成「可讀」。P1 發布後 `seq[0] = 1`，consumer 依序讀出票 0、票 1；票 2 只有在票 0 被 consumer 歸還後才能重用槽位 0。

故障模型 `MPSCLog-Broken.cfg` 只把可讀條件換成 `head < tail`。TLC 會找到 FIFO 反例：consumer 在 P1 還沒寫完時讀到 `(0,0)`，而 `accepted[1]` 是 1。

## 模型與檢查

|檔案|內容|
|---|---|
|`MPSCLog.tla`|協定、五個 safety invariant、`EventuallyDrained`|
|`MPSCLog.cfg`|正例：`FairSpec`，完整安全與 liveness 檢查|
|`MPSCLog-Broken.cfg`|負例：`UnsafeRead = TRUE`，只檢查 FIFO|
|`MPSCReplay.tla`|固定 41 步的可重播交錯，印出九個快照|

正確模型以 TLC 2.19 完整搜尋 1,777 個不同狀態，無錯誤、無死鎖、liveness 通過。故障模型在 87 個不同狀態時抓到 `FIFO` 違反。TLC 的公平性寫在 `FairSpec` 內，逐 producer 與 consumer 各用 `WF_vars`；`SPECIFICATION` 只選規格，不在 `.cfg` 寫 `FAIRNESS`。

模型把 load、check、CAS、兩次 payload 寫入、publish，以及 consumer 的 poll、兩次讀取、release 拆成獨立 action。load 只在 `seq[Slot(tail)] = tail` 時取票，因此滿佇列時 producer 不會陷入 load/check 的無進度重試。CAS 成功是取得槽位所有權的唯一依據。

## C11 的 GenMC RC11 檢查

`c/genmc_mpsc.c` 是兩名 producer、一名 consumer 的有限工作量 harness。每人寫兩筆；consumer 只從共用 ring 讀取，並在執行緒內檢查欄位互補、ID 合法且無重複，以及同一 producer 的 ordinal 嚴格遞增（`next[id]`／`assert(ordinal == next[id]++)`）。harness 直接引入 `mpsc_log.c`，跳過平台 lock-free 探測。兩名 producer 的 ID 不同，因此不符合 GenMC symmetry reduction 的「完全相同參數」條件；harness 不使用 `__VERIFIER_spawn_symmetric()`。consumer 狀態放在執行緒區域，以縮小狀態空間。

`verify.sh` 使用 `genmc/genmc` 容器，執行 `genmc -rc11 --disable-estimation -- -std=c11 -O0 c/genmc_mpsc.c`。GenMC v0.20.0（LLVM 19.1.7）結果：6 個完整執行，70 個 blocked executions，無錯誤。blocked 是 spin-loop 失敗路徑被切斷，不是未檢查的通過。把 producer 改成倒序送出時，同一條 FIFO assertion 會被觸發；因此這份 RC11 結果支持 per-producer FIFO，而不只是值域與唯一性。

`c/genmc_mp_bad.c` 是工具敏感度對照：把 message-passing 的 `ready` store 改成 relaxed，GenMC 回報 `Non-atomic race`。它不是日誌緩衝區的故障版；目的是確認這套檢查能抓到 release/acquire 被破壞的情況。容器是必要的，因為本機 LLVM 23 不在 GenMC 0.20 支援的 19–22 範圍。

## AArch64 硬體模型的 litmus 檢查

`aarch64/` 有四個 litmus tests，分離出兩條交接邊。Producer 發布：`STLR seq` 搭配 consumer `LDAR seq` 時，危險結果 `(seq=1, payload=0)` 為 `Never 0 3`；把兩端改成普通 `STR`/`LDR` 則為 `Sometimes 1 3`。Slot 歸還：consumer `STLR seq=2` 搭配下一輪 producer `LDAR seq` 時，危險結果 `(consumer read=7, producer saw seq=2)` 為 `Never 0 3`；relaxed 對照為 `Sometimes 1 3`。

`tools/herd7.Dockerfile` 建立 herdtools7 7.58 映像；`verify.sh` 在映像不存在時自動建置，並用官方 `aarch64.cat` 跑上述四個測試。litmus 刻意不用迴圈，避免 herd7 的 unrolling 警告。

這是 AArch64 正式模型的檢查，不是在 Apple Silicon 上執行 `litmus7` 的實機統計。它只驗證 payload 與世代標記的兩條 release/acquire 交接，不涵蓋完整 ring、CAS 領票或 C11/Rust 編譯器映射。

## MIPS 硬體模型的 litmus 檢查

`mips/` 把同樣兩條交接邊移植成 MIPS litmus。排序改用 `SYNC`，不是 LL/SC：LL/SC 只保證 RMW 原子性，不建立 payload 與世代標記的 release/acquire 排序。herdtools7 7.58 的 `mipsfences.cat` 也只從 `SYNC` 建立 fence relation。

`verify.sh` 現在使用 `mips-tso.cat`。此模型把 `po \ (W*R)` 與 `sync` 作為 preserved program order，檢查名為 `tso`；檔案中殘留的 `choosing pso at the moment` 註解不是有效模型結論。結果僅適用 TSO-like MIPS 核心，不是所有 MIPS 核心的通用模型；若目標核心不同，需改用對應 cat 模型重跑。

在 `mips-tso.cat` 下，四個測試的危險結果都是 `Never 0 3`。原因不是排除 store→load：`ppo = (po \ (W*R)) | sync` 明確把 W→R 從 preserved order 移除，Store Buffering 仍可發生。發布 MP 被禁止是因為 W→W 與 R→R 仍被保留；slot 歸還的 LB 形狀被禁止是因為 R→W 仍被保留。因此這組 MIPS 結果不能證明 `SYNC` 必要；敏感度仍由 AArch64 relaxed 對照與 GenMC 負面對照支持。

## C11 與 Rust 的對應

|模型|C11|Rust|
|---|---|---|
|Load / Check|`atomic_load_explicit`，tail 用 relaxed，seq 用 acquire|`AtomicU64::load`，tail 用 `Relaxed`，seq 用 `Acquire`|
|CAS|`atomic_compare_exchange_strong_explicit`|`compare_exchange`|
|寫入 / Publish|一般 payload 寫入，`seq` 用 release store|`UnsafeCell` 內的 payload 寫入，`seq.store(..., Release)`|
|Poll / Read / Release|acquire-load ready，複製兩欄，release-store `head+2`|`load(Acquire)`、複製兩欄、`store(head+2, Release)`|

- C11：`c/mpsc_log.h`、`c/mpsc_log.c`、`c/test_mpsc.c`。以 pthread 執行兩名 producer 與一名 consumer。
- Rust：`rust/src/lib.rs`、`rust/Cargo.toml`。`Sender` 可 clone/copy；`Receiver` 持有 `&mut head`。`unsafe impl Sync` 只套在私有 `Slot`，不借出 payload reference。

兩份程式都禁止票號溢位：讀到 `t >= UINT64_MAX - 2 + 1` 就回 `Exhausted`，不做 CAS；最後一張可成功預約的票是 `UINT64_MAX-2`。兩份原生測試涵蓋空讀、滿佇列重試、相異欄位 `(0,42)`、64 位元邊界，以及每人 256 筆的真執行緒 round-trip。Rust 另有 `split_keeps_unread_record`：寫兩筆、讀一筆、drop handles 後重新 `split()`，仍可讀到第二筆；這條測試在修復前會失敗。

## 回放與限制

`MPSCReplay.tla` 的九個快照是模型在固定步數的可觀測狀態。C 與 Rust 測試各自重現同一交錯，並印出 `(步號, head, tail, seq[0], seq[1], 最近讀值.a, 最近讀值.b)`。`verify.sh` 要求三份 trace 完全相等。

這些是有限模型與有限測試的證據，不是證明所有 C/C++ 弱記憶體行為、編譯器轉換、硬體 atomics 寬度或任意排程都沒有 bug。ThreadSanitizer 只觀察該次執行觸及的交錯。死亡 producer 會阻塞隊首；此設計不提供跨 producer 的跳過機制。

參考：[C11 N1570 §5.1.2.4、§7.17](https://www.open-std.org/jtc1/sc22/wg14/www/docs/n1570.pdf)、[Rust atomic Ordering](https://doc.rust-lang.org/std/sync/atomic/enum.Ordering.html)、[TLC CLI](https://github.com/tlaplus/tlaplus/blob/master/general/docs/current-tools.md)。
