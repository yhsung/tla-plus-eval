# C11 與 Rust 的 MPSC 日誌緩衝區：以 TLA+ 檢查協定並分別驗證實作

## 全域追溯矩陣

| ID | 報告 | 計畫 | 狀態 | 決策與驗證 |
|---|---|---|---|---|
| 001 | [001-tla-plus-workflow.html](reports/001-tla-plus-workflow.html) | 無 | 狀態 1：調研與決策參考 | 純視覺流程說明，不需要獨立計畫。`flow [LR]` 已渲染為實際 SVG：23 個 `rect` 節點、14 條 `path` 連線、25 個 `text` 節點；`data-lang="flow"` 為 0，STE 0 warnings。 |
| 002 | [002-automotive-mpmc-invariants.html](reports/002-automotive-mpmc-invariants.html) | 無 | 狀態 1：調研與決策參考 | MPMC 在 ISO 26262 脈絡下的 invariant 清單。區分 dequeue reservation 與 completion/reclamation；`Done` 要求 producer 完成、`head=tail` 且 consumer in-flight 為空；free 標記只能在兩欄複製完成後更新。`EventuallyDrained` 列為有公平性假設的 liveness。FIFO 定義在 successful head CAS 的線性化歷史，不以 consumer 回傳順序判定；結果用 ticket→payload 映射驗證。序列化 commit 只在 sink 要求全域有序時加入，並揭露隊首阻塞代價。渲染 STE 0 warnings，舊的完成順序等價 FIFO 字句計數為 0。 |
| 003 | [003-ffi-mpmc-vs-spsc.html](reports/003-ffi-mpmc-vs-spsc.html) | 無 | 狀態 1：調研與決策參考 | 回答 ISO 26262 FFI 是否強迫 SPSC。結論：不強迫；FFI 是干擾控制要求，不是併發拓樸限制。報告列出 MPMC 可接受條件、SPSC 或分割通道的時機、FFI 舉證清單。`flow [LR]` 已渲染為實際 SVG：12 個 `rect`、10 條 `path`、15 個 `text`；`data-lang="flow"` 為 0，STE 0 warnings。 |

## 目標與現況

從空目錄建立兩份原生實作：C11 與 Rust 各自實作 MPSC 日誌 ring，不使用 FFI。交付可執行的 TLA+ 模型、錯誤反例，以及兩份程式各自對模型的 trace 比對與真執行緒測試。有限模型、單條實作 trace 和動態 race detector 是三種不同證據；不承諾無條件「零 bug」。

採單一共享、固定容量的 ring，按**預約順序**讀取；滿時不覆寫，producer 可稍後用同一筆資料重試。這是沒有 mutex 的協定，不是嚴格 lock-free：若隊首 producer 永久停在發布之前，後面即使已發布也不能越過它。`try_read` 未取到記錄表示「隊首尚不可讀」，不代表沒有 producer 完成寫入；不宣稱是遇空才回傳失敗的可線性化 FIFO API。

## 建立可重跑的範例

### 1. 定義工作量與獨立的正確性判準

在專案根目錄新增 `MPSCLog.tla`、`MPSCLog.cfg`、`MPSCLog-Broken.cfg`、`README.md`。沒有既有模組或測試可重用；只用 TLC 內建的 `Naturals`、`Sequences`。兩個設定共用同一個模組。`Capacity = 2`、`P = {1, 2}`、`PerProducer = 2`；四筆記錄足以讓兩個實體槽位各用兩輪。模組假設 `Capacity >= 2`、`PerProducer >= 1`，P 為非空有限正整數集合。一次只允許每個 producer 有一筆進行中的 enqueue。

- `slot(t) == t % Capacity`。`tail` 是下一張預約票；`head` 是單一 consumer 的下一張票。初始皆 0。兩者是邏輯票號，不對容量取模。每槽 `seq[i]` 初始為 `i`，兩個獨立的 payload 欄位 `a[i]`、`b[i]` 初始為 `0`。第 `k` 筆（從 1 起）的識別碼是 `(p-1)*PerProducer+k`，兩欄均應等於它；0 不合法。重用槽位時保留舊資料，讓舊世代誤讀可被觀察。
- 每 producer 存 `phase[p]`（初始 `"load"`）、`ticket[p]`（初始 0）、`issued[p]`（成功預約次數，初始 0）。Consumer 存 `cphase`（初始 `"poll"`）和 `x,y`（初始 0）。`accepted`、`delivered` 初始空序列：前者按 CAS 成功的順序記 **預期的 ID**，後者記從槽位兩次讀出的 **實際值對**。它們是觀測歷史，不得用來決定演算法是否能讀寫，或直接產生 consumer 回傳值。

### 2. 把會被搶佔的位置建成不同 action

Producer 的每個箭頭各是獨立的 TLA+ action；用 `EXCEPT` 更新該 actor／槽位，所有未變的變數列入 `UNCHANGED`。不可把讀取尾端、檢查槽位與 CAS 合併成一個全域原子操作。

|目前 phase|一次 action 的 guard、效果與下一個 phase|
|---|---|
|`"load"`|仍有額度才讀取 `tail` 到 `ticket[p]`，轉 `"check"`。|
|`"check"`|讀取該槽 `seq`。若等於 `ticket[p]` 則轉 `"cas"`，否則回 `"load"`；不取得所有權。|
|`"cas"`|CAS 比較 `tail` 與 `ticket[p]`。不同時只回 `"load"`；相等時原子地加一 `tail`，同步記帳 `issued[p]`、`accepted`，轉 `"writeA"`。CAS 成功是票號唯一的依據，不重新以聯合 guard 假設 `seq` 和 `tail` 可一起 CAS。|
|`"writeA"`、`"writeB"`|分別把本筆 ID 寫入 `a[slot(ticket[p])]`、`b[slot(ticket[p])]`。前者轉 `"writeB"`；後者轉 `"publish"`。|
|`"publish"`|寫 `seq[slot(ticket[p])] := ticket[p]+1` 才轉回 `"load"`，直到額度用完。|

Consumer 只處理 `head`，不掃描其他槽。`"poll"` 僅在 `CanRead` 時轉為 `"readA"`；`"readA"` 和 `"readB"` 分別從槽位複製一欄至 `x`、`y`，後者轉 `"release"`。釋放時把 `<<x,y>>` 加入 `delivered`、寫 `seq[slot(head)] := head+Capacity`、本地 `head := head+1`，回 `"poll"`。只有 `seq` 的釋放寫入對正常 producer 可見；本地游標與觀測歷史可合併在同一步。空或未發布時 consumer 不改狀態。

```tla
CanRead == IF UnsafeRead THEN head < tail
           ELSE seq[slot(head)] = head + 1
```

這是唯一的故障注入點。`UnsafeRead = FALSE` 用世代標記；`TRUE` 模擬把「已預約」錯當成「可讀」。正確版本不靠 `UnsafeRead` 以外的 guard 偷擋負例。

### 3. 檢查安全性，以及有條件的進度

- `TypeOK`：游標、票號、seq 和計數為非負整數，各 phase 和映射定義域正確，payload／暫存欄位只含 `0` 或合法 ID，歷史內容形狀正確。`Bounded`：`head <= tail /\ tail <= head+Capacity /\ tail = Len(accepted) /\ head = Len(delivered)`。
- `ExclusiveAccess`：從 `"writeA"` 至 `"publish"` 的所有 owner 各持有 `[head,tail)` 內的有效票號；不同 owner 的實體槽不同；只要 consumer 在 `"readA"`、`"readB"` 或 `"release"`，沒有 owner 能寫它所讀的實體槽。以 phase 和票號計算，不能靠假設排除壞狀態。
- `LiveSlots`：對每張活票 `t`（`head <= t < tail`），要麼 `seq[slot(t)] = t` 且恰有一名 owner 持該票，要麼 `seq[slot(t)] = t+1` 且該槽兩欄均已等於 `accepted[t+1]`，沒有 owner 持該票。`FIFO`：`Len(delivered) <= Len(accepted)`，且每個已交付位置 `j` 都有 `delivered[j] = <<accepted[j],accepted[j]>>`。目標是完整、無重複、依預約順序；只比筆數或把讀寫當一個原子步驟都不夠。
- `Done`：所有 producer 發完額度且回到 `"load"`，`head = tail` 且 `cphase = "poll"`。定義 `PStep(p)`、`CStep` 為各自上述動作的聯集，`Next` 為任一 producer、consumer 或 `Done /\ UNCHANGED vars`。terminal 自迴圈只用在 `Done`，不全域停用 deadlock checking。
- `SafetySpec == Init /\ [][Next]_vars`；`FairSpec == SafetySpec /\ (\A p \in P : WF_vars(PStep(p))) /\ WF_vars(CStep)`；`EventuallyDrained == <>Done`。正例設定用 `SPECIFICATION FairSpec`、上述五個 `INVARIANT`（TypeOK、Bounded、ExclusiveAccess、LiveSlots、FIFO）和 `PROPERTY EventuallyDrained`。安全不靠公平性修正；TLC 對可達狀態做 invariant 檢查。公平性只用來檢查**有限工作量、每個持續可執行的參與者最終得到執行**時可全部排空，不能推導 producer 故障時仍可前進。
- 負例設定同樣的工作量，改用 `UnsafeRead = TRUE`、`SPECIFICATION SafetySpec`、只檢查 `FIFO`。刻意不讓內部 ownership 檢查提早截斷反例：要看到使用端拿到錯值，而不只是存在風險的中間狀態。

### 4. 在 C11、Rust 分別實作同一組交接動作

兩份原始碼都固定 `Capacity=2`，使用 inline storage，不配置 heap。記錄是兩個任意 `uint64_t`/`u64`，包含 0 都可合法寫入；模型的雙欄相等與正 ID 只用於有辨識力的測試資料，不是 API 限制。嘗試寫入至多讀一次尾票、讀一次世代、做一次 strong CAS。世代不符或 CAS 失敗皆回 `Retry`，不可把競爭誤報為確定已滿；失敗不占票、不修改 payload，呼叫端決定何時再試。範例的無損 workload 對同一筆資料重試，正好對應模型回 `"load"`。成功預約後直接完成兩欄寫入和發布，不呼叫外部程式、不暴露可能被遺棄的 reservation handle。讀失敗時不更動 head／輸出。

|模型 action|C11|Rust|
|---|---|---|
|`load` / `check`|`atomic_load_explicit(tail, memory_order_relaxed)`；slot seq 用 `memory_order_acquire`|`AtomicU64::load(Relaxed)`；slot seq 用 `Acquire`|
|`cas`|`atomic_compare_exchange_strong_explicit`，成功／失敗均 `memory_order_relaxed`|`compare_exchange(t,t+1,Relaxed,Relaxed)`|
|`writeA/B`、`publish`|獨占下寫普通 payload，`atomic_store_explicit(seq,t+1,memory_order_release)`|經 `UnsafeCell` 寫 payload，`seq.store(t+1,Release)`|
|`poll`、`readA/B`、`release`|acquire-load ready，再複製兩欄，release-store `head+2`|`load(Acquire)` 比對 `head+1`、複製兩欄，再 `store(head+2,Release)`|

每份程式只實作一次私有 `reserve` 和 `publish`，公開 try-write 直接組合它們；同模組測試可在兩者之間重現搶佔。只有 successful strong CAS 授權寫 payload。free/ready 的數值在**同一槽**無重複：禁止 64 位元票號溢位；兩語言都在讀到 `t > U64_MAX-2` 時永久回 `Exhausted`，不做 CAS。讀端在 `head > U64_MAX-2` 直接回無資料；最後可成功預約的 `t=U64_MAX-2` 仍可正常排空和釋放。不要用 signed difference 或 wrapping arithmetic。下面的大數邊界由原生測試負責，而非宣稱 TLC 枚舉 64 位元。

- **C11：** 新增 `c/mpsc_log.h`、`c/mpsc_log.c`、`c/test_mpsc.c`。公開 `mpsc_record`（`uint64_t a,b`）、`mpsc_log`（固定兩槽、`_Atomic uint64_t tail`、consumer 私有普通 `uint64_t head`）、`mpsc_write_result`（`MPSC_OK, MPSC_RETRY, MPSC_EXHAUSTED`）。介面 `bool mpsc_init(mpsc_log *q)`、`mpsc_write_result mpsc_try_write(mpsc_log *q, mpsc_record value)`、`bool mpsc_try_read(mpsc_log *q, mpsc_record *out)`。先 `atomic_init` 後檢查 `atomic_is_lock_free` 涵蓋 tail 和兩槽 seq；不支援便初始化失敗，不靜默走鎖。初始化須先於執行緒啟動；呼叫方保證 storage 存活、不中途複製／重設、只有一名 consumer、`out` 為獨立可寫記錄，不與 ring 重疊。不要從 producer 讀 `head`。測試作為單一 translation unit 引入 `.c` 以使用私有步驟，不新增正式的 hook 或 ABI。
- **Rust：** 新增 `rust/Cargo.toml`（無第三方相依、edition 2021）、`rust/src/lib.rs`。公開 `Record { pub a: u64, pub b: u64 }`（`Copy`）、`WriteError::{Retry,Exhausted}`、`LogBuffer::new() -> Self`、`LogBuffer::split(&mut self) -> (Sender<'_>, Receiver<'_>)`、`Sender::try_write(&self, record: Record) -> Result<(),WriteError>`、`Receiver::try_read(&mut self) -> Option<Record>`。`LogBuffer` 分成 `shared`（tail 和兩槽）與持久的 `head: u64`；兩 handle 都借用 `&shared`，只有 receiver 持 `&mut head`，不能 Clone；sender 可 Copy/Clone。重新 split 不可重設 head 或丟資料。僅支援 `target_has_atomic=\"64\"` 的目標；每槽持 `AtomicU64` 與已初始化的 `UnsafeCell<Record>`，把 `unsafe impl Sync` 限於私有 `Slot`，對其與每個 raw-pointer 存取寫明所有權及兩條 happens-before 邊；不借出 payload reference、不使用 `static mut`。測試放同模組 `#[cfg(test)]`，用 `std::thread::scope` 共用 stack 上 ring，不需 Arc。

### 5. 把 TLA+ 的一次關鍵交錯分別對到兩份真正的程式

新增 `MPSCReplay.tla`（`EXTENDS MPSCLog, TLC`）和 `MPSCReplay.cfg`。重用 `PStep(p)`、`CStep`、`CanRead` 和所有正確版本的 state，不另寫一個「預期」queue。加 `n` 初始 0（已完成步數），逐步指定下一 actor，正常步驟 `n'=n+1`。按下一個步號 `n+1` 分派：1–3=P1（三步預約）；4–9=P2（完整發布 ID 3）；10=在 `~CanRead` 才允許失敗的 poll，`UNCHANGED vars`；11–13=P1（完成 ID 1）；14–17=consumer（讀 ID 1）；18–23=P1（重用 slot 0 發布 ID 2）；24–27=consumer（讀 ID 3）；28–33=P2（重用 slot 1 發布 ID 4）；34–37、38–41=consumer（讀 ID 2、4）。只有在 `n=41 /\ Done` 才 terminal 自迴圈。Replay 的 `vars` 和 `n` 組成完整 state tuple；失敗 poll 是對正常協定可觀測的 stuttering step。用 `INIT`/`NEXT` 和 deadlock checking，不使用 fairness。TLC 在 invariant 中只對 `n \in {9,10,13,17,23,27,33,37,41}` 的每個 state 執行 `PrintT(<<n,head,tail,seq[0],seq[1],x,y>>)`；固定單 worker、無分支，所以產出九個有序快照。

兩份原生測試各提供相同的 deterministic replay：在單執行緒中以 private reserve 暫停 P1，使用正式 try-write 發 P2、正式 try-read 確認失敗，private publish 恢復 P1，餘下都走公開 API。每個 publish/try-read 要 assert 實際回傳值；讀成功才更新 harness 的 `last`（初值 `{0,0}`）。從各自的實際 head、atomic tail、atomic seq 和 `last` 輸出相同七欄，不硬編預期快照。Rust 的快照經 receiver 已持有的借用，不另存指回 `LogBuffer` 的指標。驗收是 `TLC vs C` **以及** `TLC vs Rust` 各自相等；只比較 C 與 Rust 不算。這是特定 trace 符合性，不是兩份程式的全路徑 refinement 證明。

### 6. 驗證兩語言原生邊界與併發行為

兩份原生測試皆覆蓋：空讀；填滿兩槽後第三筆回 Retry，排空一筆後重試成功；相異欄位例如 `{0,42}` round-trip；以**僅測試使用**的空 ring fixture 設 `head=tail=U64_MAX-2`，每個槽的空閒 seq 用從該 head 起映射至該槽的第一個票號，斷言最後一寫成功、再寫 Exhausted、最後一讀仍正確，之後保持空。Rust 額外以兩次 split 讀回上一輪留下的記錄。各語言另以兩名真 producer（每人 256 筆）及唯一 consumer 併發傳送 `a=(producer_id<<32)|ordinal, b=~a`。各 producer 對同一筆 Retry 就 yield 再試。Consumer 按 producer 檢查 ordinal 精確遞增、互補欄正確、各 256 筆、最後空；不用 wall-clock 當順序 oracle。為原生測試執行設 20 秒外部 timeout，失去進度須失敗，不能卡死。C 用 pthread；Rust 用 scoped threads。把 C、Rust 兩份測試都跑在各自的 ThreadSanitizer 下；動態檢查僅限觸及的排程。

### 7. 讓讀者看得懂一個正例和一個反例

`README.md` 用正體中文，先列出具體交錯：P1 取得票 0 後暫停，P2 取得票 1、寫完並發布；顯示此時 `head=0,tail=2,seq[0]=0,seq[1]=2`，正常 consumer 不能前進。P1 發布後才能依序讀 P1、P2；票 2 只能在槽 0 釋放後重用。再展示負例中 `head < tail` 如何讓 consumer 讀到零、舊值或半筆，區分手推的雙 producer 情境與 TLC 實際輸出的最短反例（後者不必動用兩個 producer）。附可直接貼入終端的兩個 TLC 命令及預期的不同結果。

列出兩個必要的實作對應：producer 對 ready 標記的 release → consumer 讀到該值的 acquire，保護本輪 payload；consumer 歸還槽位的 release → 下輪 producer 讀到 free 標記的 acquire，保護槽位重用。producer 之間以原子 CAS 領票。模型的跨執行緒可見性採順序一致的抽象；這不是 C/C++ 弱記憶體、編譯器轉換、硬體原子寬度或有限位數 ticket 溢位的驗證，不宣稱實作 data-race-free 或全面無 bug。

在 `README.md` 附上兩語言各一個 sender/consumer 最小用例與步驟 4 的 action→實際程式碼位置對照，以及步驟 5 的回放方式。引用 [C11 N1570 §5.1.2.4、§7.17](https://www.open-std.org/jtc1/sc22/wg14/www/docs/n1570.pdf) 和 [Rust atomic Ordering](https://doc.rust-lang.org/std/sync/atomic/enum.Ordering.html) 說明 release/acquire 讀到對應世代的重要性；若破壞同步，不在原生程式執行可能造成未定義行為的故障版，只在 TLC 示範。

## 驗證命令與驗收條件

以下在專案根目錄、**進入執行階段後**使用。已找到 `/opt/homebrew/opt/openjdk@21/bin/java`；不要用目前找不到 runtime 的 `/usr/bin/java`。在專案內快取 [官方 v1.7.4 JAR](https://github.com/tlaplus/tlaplus/releases/tag/v1.7.4)，不安裝全域工具。已存在的 JAR 必須核對官方發布的 checksum，不覆寫不符的檔案。

```sh
set -e
JAVA=/opt/homebrew/opt/openjdk@21/bin/java
JAR=.tlc/tla2tools-1.7.4.jar
mkdir -p .tlc
if [ ! -f "$JAR" ]; then
  curl -fL https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar -o "$JAR.part"
  printf '%s  %s\n' bee4a54f3ee3d4afc347c3240ec2d9e93b075104 "$JAR.part" | shasum -a 1 -c -
  mv "$JAR.part" "$JAR"
fi
printf '%s  %s\n' bee4a54f3ee3d4afc347c3240ec2d9e93b075104 "$JAR" | shasum -a 1 -c -
"$JAVA" -XX:+UseParallelGC -cp "$JAR" tlc2.TLC -workers 1 -metadir .tlc/good -config MPSCLog.cfg MPSCLog
if "$JAVA" -XX:+UseParallelGC -cp "$JAR" tlc2.TLC -workers 1 -metadir .tlc/bad -config MPSCLog-Broken.cfg MPSCLog >.tlc/broken.log 2>&1; then
  echo '錯誤版意外通過' >&2; exit 1
fi
grep -F 'Invariant FIFO is violated' .tlc/broken.log
cat .tlc/broken.log
```

正例須完整搜尋結束、零錯誤、無非終態死鎖、時序性質通過；不得用模擬、深度截斷或略過 liveness 替代。負例須因 **FIFO** 失敗而非語法／工具錯誤；由 trace 點名一次 CAS 預約、consumer 提前通過 guard，以及 `accepted` 和 `delivered` 的第一個不符位置。回覆給讀者時引用實際記錄的 TLC 版本、正例 distinct states、負例實際讀值與預期值，未執行之前不填造結果。[TLC CLI 文件](https://github.com/tlaplus/tlaplus/blob/master/general/docs/current-tools.md) 說明 `-config`、`-metadir` 及 deadlock 旗標。

### C、Rust 與 TLC 回放驗收命令

將以下和上述 TLC 檢查串成根目錄 `verify.sh`，`bash verify.sh` 從任何位置先切到腳本所在專案根目錄，`set -euo pipefail`。Java/JAR 可接受 `JAVA`、`TLA2TOOLS_JAR` 環境覆寫；否則用前述預設，非本機且無該 Java 路徑時用 PATH 上的 `java`。不要把工具二進位或 `.tlc/` 產物當原始碼。原生測試執行限時用 `perl -e 'alarm 20; exec @ARGV or die $!'` 前綴；兩個 C/Rust 測試程式為 timeout 的子行程本身。C 使用實體 clang、Rust sanitizer 使用本機 nightly 的 host target `aarch64-apple-darwin`。把 `$JAVA`/JAR/TLC 正規模式輸出的狀態數與驗證方式告知讀者。

```sh
"$JAVA" -XX:+UseParallelGC -cp "$JAR" tlc2.TLC -workers 1 -metadir .tlc/replay -config MPSCReplay.cfg MPSCReplay > .tlc/replay.log
cc -std=c11 -Wall -Wextra -Werror -g -O1 -fsanitize=thread -pthread c/test_mpsc.c -o .tlc/c-test
rustc --edition=2021 --test --target aarch64-apple-darwin -Zsanitizer=thread -Copt-level=1 -g rust/src/lib.rs -o .tlc/rust-test
export TSAN_OPTIONS=halt_on_error=1
perl -e 'alarm 20; exec @ARGV or die $!' .tlc/c-test > .tlc/c.log
perl -e 'alarm 20; exec @ARGV or die $!' .tlc/rust-test --nocapture --test-threads=1 > .tlc/rust.log
for name in replay c rust; do
  grep -Eo '<<[[:blank:]]*[0-9]+([[:blank:]]*,[[:blank:]]*[0-9]+){6}[[:blank:]]*>>' ".tlc/$name.log" | tr -d '[:blank:]' > ".tlc/$name.trace"
  test "$(wc -l < ".tlc/$name.trace")" -eq 9
done
diff -u .tlc/replay.trace .tlc/c.trace
diff -u .tlc/replay.trace .tlc/rust.trace
```

若 Rust 的 sanitizing runtime 無法載入，先以 `DYLD_LIBRARY_PATH="$(rustc --print target-libdir)${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}"` 啟動該二進位檔。若主機確實不支援某 sanitizer，仍執行未加 sanitizer 的該語言測試與 trace 比對，將缺口明示為未通過該驗收，不得以普通測試代稱 race 檢測。出現 race 報告時不得忽略、過濾或判為成功。最後分別報告 C 和 Rust 的驗證結果，不把任何一份的通過推論到另一份。

## 最新驗證狀態（2026-12-02 至 2026-12-03）

`bash verify.sh` 在兩個目錄皆完整通過：TLC 正例完整搜尋 1,777 個不同狀態，故障模型抓到 FIFO 違反；C11 與 Rust 在 ThreadSanitizer 下通過，TLC/C/Rust 的九個回放快照相等。Rust 初版曾把 `head` 複製進 `Receiver`，造成跨 `split()` 遺失未讀游標；已依本計畫改為 `Receiver { head: &mut u64 }`，加入 `split_keeps_unread_record` 回歸測試（先觀察到失敗，再修復），並把驗證腳本改成不綁死測試數量。目前 Rust 共 7 項測試皆通過。

新增 C11 的 RC11 檢查：`c/genmc_mpsc.c` 用兩名不同 ID 的 producer、一名 consumer，每人兩筆；GenMC v0.20.0 在 `-rc11` 下完成 6 個完整執行，70 個 blocked executions，無錯誤。`c/genmc_mp_bad.c` 的鬆散 `ready` store 對照會被回報 `Non-atomic race`，確認檢查對 release/acquire 缺失敏感。此檢查以有限工作量與 GenMC spin-loop 切斷為界限，不推廣到無界執行或 AArch64 硬體模型。

覆核時發現初版 GenMC harness 對兩名不同 ID 的 producer 標了 symmetric spawn，與 GenMC 要求的「完全相同參數」不符；已移除該標記並重跑。完整執行數與 blocked 數不變，結果仍為無錯誤。

再次覆核發現 RC11 harness 只檢查值域與唯一性，無法排除同一 producer 兩筆倒序交付。已把原生測試的 `next[id]` 與 `ordinal == next[id]++` 搬進 GenMC consumer；正例仍為 6 個完整執行、70 個 blocked、無錯誤。倒序送出的暫時 variant 會觸發同一條 FIFO assertion，確認新檢查有效；該 variant 已刪除，不列為交付物。

新增 AArch64 正式模型的 litmus 檢查。`aarch64/` 內四個測試覆蓋 producer 發布與 slot 歸還兩條 `STLR`/`LDAR` 交接；兩條正確路徑的危險結果皆為 `Never 0 3`，兩條 relaxed 對照皆為 `Sometimes 1 3`。`tools/herd7.Dockerfile` 固定 herdtools7 7.58，`verify.sh` 在映像不存在時自動建置。此檢查不包含實機 `litmus7`、完整 ring 或 CAS 領票。

MIPS litmus 檢查改以 `mips-tso.cat` 執行。`mips/` 的四個測試仍用 `SYNC` 建立排序，不用 LL/SC；此模型以 `po \ (W*R)` 與 `sync` 作為 preserved program order，檢查名為 `tso`。四個危險結果皆為 `Never 0 3`，原因不是排除 W→R；`ppo` 明確移除 W→R，Store Buffering 仍可發生。發布 MP 被禁止是因為 W→W 與 R→R 保留；slot 歸還的 LB 形狀被禁止是因為 R→W 保留。因此 TSO-like MIPS 無法區分 `SYNC` 是否必要；敏感度由 AArch64 relaxed 對照與 GenMC 負面對照支持。檔案中殘留的 `choosing pso at the moment` 註解不影響有效的 `tso` 檢查，但報告仍須標註 TSO-like 核心假設。
