# R2I — Canvas notification traversal / main-queue lifecycle

Ngày 2026-12-02; baseline `eb411df4a9ca1a464d7d30323dee7fca5f3b7e16`, working tree sạch trước lượt này. Cohort tiếp theo của R2-02/R2-03 sau R2H. [Closure status](AUDIT-CLOSURE-STATUS-2026-12-01.md) vẫn PARTIAL / release NOT_READY.

## 1. Findings và thay đổi

| ID / severity / certainty | File + function; vấn đề / reproduce / impact | Sửa cụ thể |
|---|---|---|
| R2I-01 / High / potential process crash, confirmed missing containment in source | `TLinkIOSTweak/CanvasFingerprintHooks.x.PXStageDocumentStartScriptsForExistingWebViews`: một configuration/controller getter hoặc optional installer throw sẽ abort toàn lượt; exception trong main-queue block có thể thoát callback. Reproduce bằng facade getter/installer throw, đặt sibling/descendant khỏe sau node đó. Chưa có bằng chứng crash trên device. | Tách `PXRunCanvasDocumentStartStage`; catch optional staging theo node, vẫn xét children và sibling/window khác. `subviews` lỗi chỉ mất subtree đó. Discovery/allocation exception dừng lượt và finally restore state; notification sau được retry. Direct construction/getter hook bodies và `%orig` propagation không đổi. |
| R2I-02 / Medium / potential callback reentry, source-admitted path | Same function: notification được gửi đồng bộ từ accessor/installer/dealloc callback có thể gọi lại walker trên main với cùng UI graph và inherited operation; repeated callbacks làm tăng stack và duplicate work. | Main-only running/again flags. First ordinary main request vẫn inline; reentrant request đánh dấu một follow-up, chỉ enqueue sau cleanup. Pending callback bị nested main run loop tiêu thụ cũng chỉ đánh dấu, không tự queue liên tục khi outer walk còn chạy. |
| R2I-03 / Medium / conditional exception lifetime risk | Old block giữ application/windows/stack/view qua ARC locals và fast enumeration; recovery/caller catch dưới plain ARC không bảo đảm release khi Objective-C exception unwind. Giữ UI graphs sau một failed optional refresh là tác động có thể xảy ra, chưa có measurement/native pass mới. | Hoist named roots, indexed window/children traversal, per-node và outer finally nil cleanup. Runtime operation bắt đầu trong main execution frame, không capture UI graph hoặc snapshot trong queued block. Native fixture có weak lifetime oracles sau pool drain ở cả hai ARC modes. |
| R2I-04 / Medium performance / confirmed unbounded pending-job count under burst, magnitude unmeasured | Background notification nào cũng dispatch thêm một full-tree walk. Reproduce bằng 200 concurrent requests trong lúc main chưa phục vụ queue: old source có thể xếp 200 walks, dù mỗi job chỉ đọc state lúc chạy. | Một pending bit dưới scalar-only scheduler mutex gộp các background requests đang chờ. Pending bit được clear trước execution để update đến trong lượt chạy vẫn có follow-up. Không timer/delay/sync dispatch/polling. Không gộp ordinary main requests vốn đang chạy inline. |
| R2I-05 / Low / defensive malformed graph edge, not a normal UIKit-tree claim | Traversal không có visited identity; duplicate roots/shared node bị duyệt nhiều lần, custom `subviews` trả cycle có thể không kết thúc. UIKit tree bình thường không có cycle; không khẳng định đây là common app bug. | Strong identity `NSHashTable`, check/mark trước staging và descent. Mỗi identity được xét một lần trong một fixed discovered graph. Child array copy detach mutable facade/provider output; failed table/stack allocation không đi vào traversal thiếu visited protection. |

Không phát hiện Critical mới trong cohort này. Các failure modes trên được phân biệt với lỗi đã quan sát trên device; native facades chưa chạy ở Windows.

## 2. Ordering / concurrency / behavior

- `PXStageDocumentStartScriptsForExistingWebViews`: normal main request chạy ngay; background request chỉ chạm pending-bit mutex rồi queue. `gCanvasStageRunning` và `gCanvasStageAgain` chỉ đọc/ghi trên main. `gCanvasStageQueued` chỉ qua exchange có mutex; không giữ lock qua UIKit/Foundation/provider/dispatch hoặc lock cache R2H.
- Queued callback không capture application, windows, controller hay runtime view. Nó clear pending bit rồi gọi entry point; main walker mở lexical runtime operation lúc execution. RootHide tiếp tục dùng existing inherited-scope semantics, không override outer operations hoặc thay source authority. Fresh standalone callback không dùng snapshot của thread gửi notification; không hứa độc lập với mọi outer scope trong arbitrary nested host callbacks.
- Reentry trong active walk chỉ set again. Outer finally dọn graph, clear running, clear again rồi queue một follow-up; nếu background job đã pending thì reuse pending job. Không loop inline để đuổi mọi notification mới. Nested run loop case không requeue liên tục trong khi outer traversal còn active.
- Coalescing là latest-state staging khi job thực thi, không replay từng trạng thái trung gian của burst. Cache/scope invalidation vẫn xảy ra ở **từng** refresh như cũ trước staging request. Một ordinary main request vẫn chạy ngay dù background callback đã pending; callback đó vẫn có thể tạo thêm một lượt về sau. Không tự hủy job bằng timing heuristic.
- Một installer fail không ngăn child traversal; accessor `subviews` fail không thể tự dựng lại subtree. Discovery/table/array failures dừng lượt, không báo refresh thành công hay tự retry timer. Native hook calls ngoài optional traversal vẫn giữ exception behavior cũ. Catch chỉ dành cho Objective-C exceptions, không phải giải pháp memory corruption hoặc termination của process.
- Order giữ window order và last-child-first DFS cho normal tree. Giữ canonical installer, script sources/markers/child order/document-start policy. Không `evaluateJavaScript`, remove scripts, observer/hook mới, offscreen registry hay live-document revocation.
- Không sửa settings/seed/cache R2G/R2H, refresh body, constructor/admission/synchronous RootHide bootstrap, hook bodies, `%orig`, filter, dependency, package metadata, control/postinst, ARCHS hoặc writer engine.

## 3. Memory / performance và giới hạn

Theo [Clang ARC exception rules](https://clang.llvm.org/docs/AutomaticReferenceCounting.html#exceptions), plain Objective-C ARC không tự bảo đảm normal strong-variable/full-expression releases khi exception unwind; vì vậy chỉ thêm catch không đủ cho recovery. Named finally cleanup xử lý các roots do walker này sở hữu. Không tuyên bố mọi hidden temporary, Foundation/UIKit implementation hoặc `PXApplicationWindows()` internals đã exception-safe.

[Apple objectPointerPersonality](https://developer.apple.com/documentation/foundation/nspointerfunctions/options/objectpointerpersonality) mô tả pointer hash/direct equality; kết hợp strong memory giữ objects qua lượt duyệt. Walker không gửi custom `hash`/`isEqual:` để quyết định visited. Existing scene-discovery helper vẫn có logic/enumeration riêng; patch không đổi hoặc ký toàn bộ helper đó.

Relative costs, không có benchmark:

| Workload | Expected cost / tradeoff |
|---|---|
| Background requests trong lúc main chưa consume job | Scheduler mỗi request **low**, một short mutex + scalar; thay N queued traversals bằng một pending callback. Lợi ích có thể **moderate/high** khi graph lớn và burst lớn; chưa đo CPU/latency thực tế. |
| Ordinary main request | Vẫn full synchronous tree walk; thêm visited hashing/retains và child snapshots. Extra cost **low/moderate**, có thể cao khi hierarchy rất lớn; không claim mọi refresh nhanh hơn. |
| Fixed discovered graph | Traversal expected O(V+E), visited memory O(V), stack/window/children snapshots giữ thêm references. Strong visited giữ processed nodes đến cuối lượt, tăng peak retention so với old DFS. Không persistent cache/registry. |
| Reentrant burst | Không recursive full walk; một follow-up request cho active pass. Không rate limiter: app liên tục phát notification qua mọi getter có thể tiếp tục tạo các lượt queued về sau. |

Chưa có frame/time budget cho main traversal; không tự chia lượt qua nhiều run-loop ticks vì sẽ đổi staging timing. Không có hard bound nếu malicious getter liên tục sinh graph mới. UIKit child reparenting trong callbacks được đọc theo snapshot từng node, không phải atomic snapshot toàn hierarchy. Offscreen/detached controllers, discovery-helper scene compatibility/exception lifetime, shared controller staged qua nhiều webviews, global source/cache notification ordering và script-history growth R2F còn OPEN/design/evidence; không suy ra immediate/global revocation hoặc full Canvas completion.

## 4. Verification

New suite: `scripts/test_canvas_notification_traversal.py`, fixture `tests/PXCanvasNotificationTraversalTests.m`. Extract **nguyên vùng bốn function production** cùng state/prototype, không dependency substitution hoặc copy implementation để test riêng. Real Foundation/identity table/os_unfair_lock/GCD/main run loop; UIApplication/UIView/WK classes, installer và runtime scope là facades. R2F/R2G/R2H fixtures tiếp tục kiểm owner/settings/cache ở boundary riêng, không gọi facade là native UIKit/WebKit test.

Native matrix được nối workflow/release: rootful + RootHide × `-fno-objc-arc-exceptions` + `-fobjc-arc-exceptions`. Cases gồm synchronous DFS, pointer identity/cycle/shared node, per-node/config/controller/install/subviews faults, missing app/discovery fault, background burst/current windows/current generation, reentry, nested run loop, already-pending + inline main request, queued failure/state reuse, defensive wrong-thread rejection và selected weak lifetime checks sau pool drain. Test tạo cycle phải tự break cycle đó; không dùng expected leak của fixture làm oracle.

Local Windows:

- **85/86 Python + 5/5 Node pass**. Known baseline failure: Keychain retirement Git Bash `mkdir /c/Users/ADMIN: Permission denied` (4 failed, 1 error, 1 skipped); không sửa/bỏ gate để làm xanh.
- Source hardening / RootHide static-build / package metadata gates pass; metadata negative controls 6/6.
- New suite source/CHECK validation, 20 source negative controls, exact extraction, bốn compile + bốn run **recipe captures** pass. Capture không execute compiler/binary; không phải native result.
- Preservation: Canvas ngoài đúng notification traversal region byte-identical; prior code/test files ngoại trừ release list unchanged. CI chỉ thêm một matrix step; no package/bootstrap/workflow lane changes. Manifest giữ statuses/counts/rollout.
- `git diff --check` pass. Logs/recipes local dưới `%TEMP%/px-r2i-checks`.

Chưa compile/run native, Logos/Theos, install/device iOS 15.8.8/AIDA64 hoặc đo performance cho candidate này. R3 cần evidence gắn commit/artifact/lane; R4 cần measurements. Xác nhận build cũ không tự ký các thay đổi mới.

## 5. Disposition / next scope

R2I-01–04 IMPLEMENTED tại optional notification walker/scheduler boundary; R2I-05 defensive handling IMPLEMENTED, không nâng thành full adversarial UIKit guarantee. Device/compiler/performance validation vẫn pending. R2-01/R2-02/R2-03 và chương trình giữ PARTIAL; source manifest vẫn 19 groups / 25 writers, `4C.2H5S-partial`.

P1 tiếp theo trong R2-03 là disposition các findings còn mở của **active GPS đang hỗ trợ**, đi kèm thu evidence CI R2E–R2I. Không mở movement simulation đã DEFERRED_COMPATIBILITY, Backup/Restore roadmap hoặc refactor vô hạn. Các giới hạn script history/offscreen/discovery/R4 ở trên được giữ rõ, không coi là đã giải quyết nhờ walker này.
