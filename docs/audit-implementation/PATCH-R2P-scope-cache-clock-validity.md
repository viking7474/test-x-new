# R2P — scope decision cache age / rollback reload validity

Ngày 2026-12-10; baseline `8f4ff0e`, working tree sạch, đã có R2O. [Closure status](AUDIT-CLOSURE-STATUS-2026-12-01.md) vẫn PARTIAL / release NOT_READY; không suy native/device pass từ commit mới.

## Findings và fixes

| ID / severity / certainty | File + function; vấn đề và impact | Implementation |
|---|---|---|
| R2P-01 / Medium / confirmed TTL validation bug | `common/IdentifierManager.m`, `isApplicationEnabled:` và `shouldSpoofForBundle:` chỉ kiểm age `<30`. Sau rollback, timestamp 2000 với now 1000 cho age -1000 nên cache vẫn hit. Positive hoặc negative decision có thể vượt thời hạn cache dự kiến. Khi current local scope khác cached decision, kết quả cũ vẫn được dùng. | Shared scalar `PXScopeDecisionAgeIsFresh`: finite age, `age >= 0`, `age < 30`. Hai readers dùng helper, giữ numeric/string timestamp conventions của enabled cache và NSDate payload của spoof cache. |
| R2P-02 / Medium / confirmed reload liveness bug | `isApplicationEnabled:` dùng `now - _appEnabledLastReloadTime >60` cho missing-app discovery. Clock lùi hoặc prior timestamp NaN/+Inf có thể chặn reload rất lâu/không bao giờ, dù cache decision đã miss. App mới xuất hiện trong scope source không được phát hiện qua đường fallback này. | `PXScopeReloadIsDue`: valid finite now; reload khi previous nonfinite, now trước previous, hoặc delta `>60`. Marker vẫn được gán sau existing reload invocation. Invalid current clock không phát động source reload liên tục. |

Reproduce tối thiểu: seed cached opposite decision với timestamp `now+3600` rồi query direct scope; trước fix hit cache, sau fix recompute. Cho missing app, đặt lastReload `now+3600`, source đã chứa app mới; trước fix skip loader, sau fix existing loader được gọi. Native fixtures mới chứa reproducer nhưng chưa execute tại Windows; source predicates và negative controls được kiểm local. Không báo có device incident hoặc crash mới.

## Behavior được giữ

- TTL vẫn exclusive 30 giây: age 0 và 29.999 fresh, age 30 miss. Ordinary reload throttle vẫn strict `>60`, không đổi thành `>=60`. Timestamp 0 không tự thành invalid; sign của elapsed age quyết định.
- Cache packet shape, key namespace, decisions/scope precedence, case-insensitive và extension fallbacks giữ nguyên. Negative và positive cache đều chịu cùng validity rule. Không đổi nguồn clock sang monotonic hoặc persisted schema.
- RootHide injected return từ captured snapshot trước legacy cache/clock/throttle như trước. RootHide manager và rootful live branches nhận fix. Không đổi lexical read operation, synchronous cold bootstrap, hooks, source capture hoặc runtime snapshot code.
- Missing-app reload vẫn là existing `loadScopedApps`; API/error/throttle policy khi loader fail giữ nguyên, gồm marker được stamp sau invocation. Patch không thêm retry loop, queue, timer hoặc observer.
- Logging throttle vẫn dùng policy cũ; không đổi clock/log semantics chỉ để refactor. Không tự clear cache toàn process hoặc phát notification vì một timestamp bị reject.

Đây là validity correction tại cache checkpoint, **không phải** full real-time TTL guarantee: clock đứng yên, forward jump hoặc nhiều lần oscillation vẫn có semantics của wall clock. Không claim mọi source update/revocation đã converge. Existing direct-positive membership path không tự reload disk khi entry đã có; fix này không tạo cơ chế global live revocation. Normal explicit scope adoption/invalidation giữ nguyên.

## Performance / memory / concurrency

Hai helpers chỉ làm scalar arithmetic/comparisons; không Objective-C allocation, lookup, I/O, lock hoặc callback. Normal cache hit giữ số `[NSDate date]` call sites như trước; expected incremental cost **negligible/low**, chưa benchmark. Không claim CPU hoặc launch time giảm.

Future/invalid age nay dẫn đến existing cache miss: có thể allocate cache packet mới hoặc đọc scope trên missing-app rollback path. First recovery có thể có **moderate** I/O/latency theo source size; đây là work correctness cần thiết, không phải busy polling. Sau valid read, existing marker/cache được re-arm. Repeated clock oscillation có thể tăng miss/reload; R4 phải đo actual workload nếu gặp.

Không thêm object roots hoặc ownership cycle. Không thay concurrency của mutable settings/cache dictionaries, whole-method reentry hoặc source-to-cache ordering; patch không được dùng để ký toàn IdentifierManager thread-safe. Không giữ lock qua reload hoặc thêm main-thread assumption.

## Tests và verification

New `scripts/test_scope_cache_clock.py` / `tests/PXScopeCacheClockTests.m`: exact two scalar helpers, scope-record helper và hai production readers; chỉ namespace bốn `[NSDate date]` dependency calls để dùng controlled time, vẫn trả real NSDate. Foundation và actual `PXRuntimeReadSnapshot`/bool reader được link. Reload/scope facade kiểm invocation; extension matcher và lexical read-scope facade không đại diện cho full hook/runtime behavior.

Matrix rootful/RootHide × plain ARC/ARC-EH: zero/30/exclusive TTL; future positive/negative decisions; clock rollback; NaN/±Inf numeric timestamp; exact 60 và `>60`; future/nonfinite prior reload marker; invalid-now scalar policy; throttle re-arm và RootHide captured bypass không clock/reload work. Không cần tạo invalid NSDate để kiểm NaN scalar contract.

Existing device-group fixture vẫn compile các actual readers với hai helpers; thêm real-clock future packets và actual SourceStore reload discovery sau future/NaN throttle. Kiểm read có xảy ra và source bytes/notification count không đổi. Các scope lifecycle/cache/adoption/extension cases cũ giữ nguyên. Source transaction gate chuyển literal comparisons sang helper contracts, giữ exact TTL/throttle/bypass/packet invariants.

Local Windows:

- **91/92 Python +5/5 Node pass**. Only known Keychain Git Bash `/c/Users/ADMIN: Permission denied`, 4 failures /1 error /1 skipped; không disable gate.
- Source hardening, RootHide build/package static gates, metadata negatives 6/6, **16 new negative controls**, CHECK arity, exact fragments và diff checks pass.
- **6 compile +10 run recipe calls captured**: new four scheme×ARC pairs và device-group two compiles×three runs. Chưa execute native, không có assertion totals/Theos/device/profiling pass mới để ký.

## Preservation / disposition

Production change chỉ gồm hai private scalar helpers và ba gate expressions trong `common/IdentifierManager.m`. Các phần khác của hai reader methods, cache payloads/properties/init, R2O settings loader, writers/migration, GPS R2L–N, all hook files, bootstrap/ElleKit/package và movement giữ nguyên. Existing source/CI fixture wiring được mở rộng; manifest chỉ thêm globalScope reader note, không đổi enrollment.

Scoped raw-byte reconstruction kiểm full production file; **482 baseline code/test/workflow files khác unchanged**. Hai new script/fixture files được thêm riêng; không dùng số files hoặc assertion để tính completion percentage.

Manifest giữ 19 source groups /25 writers, statuses và H5S-partial. R2-02/03 có implementation cho hai cache findings này, R2-01/source authority và remaining lifecycle/cache guarantees vẫn mở. Native/package/device evidence R3 và actual profiling R4 cần gắn đúng candidate. Không ký full performance, whole scope convergence hoặc release từ source test counts.
