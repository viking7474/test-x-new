# R2H — Canvas decision/session cache và reset lifecycle

Ngày 2026-12-02; baseline `bd536461bfcc75221e484aaa4726b5c2ceb63f44` đã gồm R2C–R2G, working tree sạch trước lượt này. Tiếp tục R2-02/R2-03; [closure status](AUDIT-CLOSURE-STATUS-2026-12-01.md) vẫn PARTIAL / release NOT_READY.

## 1. Findings / implementation

| ID / severity / certainty | File + function / reproduce / impact | Thay đổi |
|---|---|---|
| R2H-01 / High / confirmed source race | `CanvasFingerprintHooks.x.shouldProtectBundle`: pause slow source read sau cache miss, clear cache bằng notification, resume old loader. Nó có thể republish old YES với fresh timestamp, kéo dài stale enablement thêm TTL. | Decision epoch capture trước read; publish chỉ khi epoch và root basis còn khớp. Observed invalidation trả NO, không cache old result. Newer same-key publication thắng old loader; unrelated-key conflict merge từ root mới mà không gọi lại provider. Warm-hit callback invalidation cũng recheck epoch trước return. |
| R2H-02 / Medium / confirmed reset race | `getNoiseSeedForBundle`: RNG candidate sinh trước reset nhưng chưa publish, reset clear, rồi old candidate được insert sau clear. | Seed epoch riêng, chỉ tăng cho profile/reset rotation. Observed reset bỏ candidate và retry một lần; nonrotating settings clear không làm đổi in-flight/session seed. Concurrent same-key losers dùng published winner, khác key merge. Normal range/RNG API/distribution 1…1,000,000 giữ nguyên. |
| R2H-03 / Medium / source-confirmed clock edge | Rootful TTL dùng NSDate; negative wall-clock delta vẫn `<300`, nên clock rollback có thể kéo dài cache. Spoofed NSDate cũng có thể ảnh hưởng freshness. | Giữ TTL 300 giây/exclusive boundary, chuyển sang continuous monotonic raw clock; finite và nonnegative age mới hit. Valid zero timestamp được giữ, clock failure đọc provider không tạo cache entry mới, restore errno. |
| R2H-04 / Medium / potential reentry/deadlock/exception issue | Dictionary lookup/insertion, NSNumber conversion, NSDate arithmetic và removeAllObjects chạy dưới `gCanvasCacheLock`; callbacks/exception trong Objective-C work có thể reenter hoặc bỏ unlock. | Immutable root snapshots; lookup/convert/box/copy ngoài lock. Lock chỉ giữ pointer/epoch comparisons/swaps với finally unlock. Displaced roots được giữ và release sau unlock để graph dealloc không chạy trong lock. TLS producer guards + named finally cleanup, caller key copy trước providers. |
| R2H-05 / Low performance / confirmed unnecessary work | RootHide decision bỏ qua cache hit nhưng vẫn tạo timestamp/key, lock/read/write maps mỗi lần. | RootHide decision dùng captured-operation providers như cũ, không clock/decision map/boxing. Session seed cache vẫn dùng khi stable mode tắt. |
| R2H-06 / Low representation edge / helper-admitted input, no device evidence | Flat map dùng cả bundle ID và `ID_timestamp`; arbitrary nonempty helper keys có thể collision với derived key/type. Không khẳng định đây là normal CFBundleIdentifier được Apple cho phép. | Mỗi decision key giữ một NSValue scalar record gồm bool + loadedAt; bỏ derived timestamp keys. Normal bundle/key contract không đổi. |

Code chỉ thay cache declarations/helpers, hai cache producers, cache-clear phần refresh callback và bỏ obsolete `PXEnsureCanvasCache()` call/function. Static nil roots là empty initial/reset state nên không cần mutable allocation/dispatch_once ở ctor. Mọi capability/prime/scope gates, observers, `%init` và timing bootstrap còn lại giữ nguyên; không dời RootHide cold bootstrap sang queue.

## 2. Ordering và failure contract

- Cache root là immutable NSDictionary; publish là compare-root + compare-epoch **dưới mutex**, không gọi nó là lock-free algorithm. Dictionary copy/update/boxed decode nằm ngoài mutex. ARC retains cho known immutable roots vẫn có trong pointer capture/swap; không hứa zero Objective-C runtime work tuyệt đối.
- Decision rootful: ordinary warm hit giữ cached true/false đến exclusive 300s hoặc notification invalidation. Same-key winner được dùng thay vì overwrite bằng slower provider; stale observed epoch không return old result. Epoch check là linearization point, không thể hứa revoke return đã được admit trước một notification xảy ra sau checkpoint.
- RootHide decision không thêm process-global TTL; lexical runtime operation và master/Full Mode precedence giữ như R2G. Không chuyển nguồn settings hoặc bỏ snapshot authority.
- Seed: cached winner giữ process/session semantics. Settings/scope/canvas toggle notifications chỉ clear decision; resetCanvasNoise/profileChanged rotate seed như cũ. Single observed reset redraw; repeated reset storm dừng sau **hai attempts**, trả neutral 1 **không cache**. Đây là thay đổi failure/reentry/storm behavior có chủ đích; không bảo đảm fingerprint ổn định qua một chuỗi reset liên tục. RNG có thể ngẫu nhiên trùng value giữa generations như trước, không thêm rejection sampling.
- Optional provider/boxing/decode/copy exception trả NO hoặc 1 và restore inherited guard. Cache success không phải source/publisher/distribution acknowledgement. Caller key detach bảo vệ lookup/publish khi callback đổi NSMutableString.
- Refresh vẫn invalidate shared scope → clear own caches/epochs → stage document-start scripts. Stage exception vẫn propagate; notification-name root được finally cleanup. Không thêm observer, queue, retry timer, live-document evaluation hoặc UI view registry.

## 3. Clock / compatibility evidence

Chọn `clock_gettime(CLOCK_MONOTONIC_RAW, ...)`: [Apple Libc implementation](https://github.com/apple-oss-distributions/Libc/blob/main/gen/clock_gettime.c) map RAW vào mach_continuous_time; [Apple continuous-clock reference](https://developer.apple.com/documentation/driverkit/mach_continuous_time?changes=_1) mô tả clock vẫn tăng khi máy ngủ. Đây là primary reference cho lựa chọn clock; actual sleep/wake/device timing còn thuộc R3/R4. Không dùng uptime clock bỏ sleep để vô tình giữ cache thêm sau wake. API family có trong target iOS hiện tại; không mở rộng support matrix hoặc thay clock của subsystem khác.

Decision record là private in-memory NSValue, không serialize schema/prefs. Bool/time được initialized rõ, type/size checked trước decode. Cache roots chỉ chứa frozen key + own boxed records/numbers; không giữ controller/provider block. Nil roots thay thế removeAllObjects; refresh giữ old graph qua swap rồi release ngoài lock. Per-bundle map vẫn có thể tăng nếu arbitrary callers tạo vô hạn key; không tự nhận memory bound mới.

## 4. Performance / tradeoff

Warm rootful bỏ NSDate/timestamp-key allocation và Foundation work dưới lock, nhưng thêm scalar epoch validation và NSValue decode ngoài lock; có hai short lock checkpoints. RootHide decision bỏ toàn bộ unused map/clock path. Expected relative cost **low** trên normal warm calls; không có benchmark/whole-app improvement claim.

Miss publish tạo immutable copy theo số cached keys và có contention retry khi root khác key đổi. Provider không bị polling/re-read trong merge loop. Đây không phải timer busy polling, nhưng continuous unrelated writers có thể gây nhiều copy/retries hoặc starvation; miss cost **moderate, potentially high under pathological contention**, chưa đo. Same-key race thường adopt winner. Seed reset attempts bounded; underlying short mutex contention không biến thành fairness guarantee. Không thêm lock xuyên I/O/RNG/Objective-C providers.

## 5. Regression / validation

New `scripts/test_canvas_cache_lifecycle.py --native` + `tests/PXCanvasCacheLifecycleTests.m` extract đúng **10 cache/refresh bodies** (rootful-only clock/codec guarded). Real Foundation dictionaries/NSNumber/NSValue, os_unfair_lock, Objective-C associations-free cache objects và GCD; namespace-substitute clock/RNG/NSValue factory, master/full-mode/scope/UI-stage dependencies là facades. Four compile/run pairs rootful/RootHide × plain ARC/ARC-EH ở `-O0` được nối CI/release.

Cases: true/false warm hits; 300 boundary, zero/rollback/clock failure; decision clear trong slow provider và warm decode; RootHide no clock/map, full-mode parity; seed reset trong RNG, nonrotating clear, repeated-reset bound, stable warm hit/reentry; mutable input freeze; deterministic partner-thread same-key winner/other-key merges; 32 concurrent cold readers; notification rotation/order; provider/box/decode/stage failures; dealloc callback re-acquires mutex và selected plain-ARC pool-drain lifetime. Clock/RNG/environment/provider callbacks controlled; không phải test actual iOS sleep, source I/O, Darwin delivery hoặc UIKit traversal.

P3 static assertion được cập nhật từ mutable-map initialization count sang immutable nil-root contract; các source/concurrency checks khác giữ nguyên. R2C–R2G fixtures và five Node suites không bị giảm assertions. Local Windows: **84/85 Python + 5/5 Node**, source/RootHide static-package gates, **20 negative source controls**, CHECK/exact bodies/four recipe captures/preservation/diff pass. Suite Keychain migration vẫn baseline Git Bash `/c/Users/ADMIN` permission failure. Chưa compile/run native tại Windows; native/Foundation/Logos/Theos/device/performance sign-off còn chờ macOS/iOS.

## 6. Còn mở / priority tiếp theo

- **P1 UI notification traversal/lifecycle:** view-walk heavy work/exception roots, duplicate jobs/order, hidden/offscreen controllers và actual main-stage behavior; R2H chỉ sửa cache-clear ordering/roots trong refresh, không sửa traversal body.
- **P1/P2 native compatibility:** WKNativeCanvas private method/data-format contract, cross-process/iOS/architecture evidence; RNG/clock hook interference và actual device sleep/profile/toggle smoke tests.
- **P2 script history/profiling:** bounded controller script history/content-world/host ordering contract và before/after CPU/I/O/latency. R2F history finding vẫn OPEN.
- Physical prefs/cfprefsd/external writers, rootful identity/settings tuple và total source-to-cache publication không trở thành transaction chỉ nhờ epoch. Invalidation chỉ bao delivered cooperating callbacks; undelivered notification hoặc source đổi không báo vẫn theo TTL policy.

FNV/native byte PRNG, R2G typed readers/runtime packet, R2F owner/JS, package/ElleKit/ARCHS, all bootstrap/constructor logic ngoài obsolete cache-init call, movement deferred và Backup/Restore roadmap giữ nguyên. Manifest vẫn **19 sources / 25 writer records**, statuses / `4C.2H5S-partial`. R2-01–03/R3/R4 và release NOT_READY còn mở.
