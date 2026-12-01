# Patch 8H — UserDefaults getter / traversal boundaries

Ngày 2026-12-01. Baseline `a5dc447` gồm Patch 5E/8G; working tree sạch trước lượt này. Người dùng yêu cầu tiếp tục và gom nhiều hạng mục. Đây là batch correctness + giảm work đã thấy trong source, không phải kết luận profiling hay hoàn tất toàn audit.

## Phạm vi và finding

Đã đọc toàn bộ `UserDefaultsHooks.x`, gồm helper scope/source, tám getter đang bật, bốn setter nằm trong `#if 0`, notifications và ctor; đối chiếu `UserDefaultsUUIDManager`, pure helpers, captured-reader contracts và wiring tests. `CoreDataHooks.x` và `AppGroupHooks.x` hiện rỗng, không phải implementation cần migrate trong batch này.

| Priority / severity | Finding và bằng chứng | Thay đổi / tác động |
|---|---|---|
| P1 / High, potential reentry | Guard cũ được bật sau `%orig` và sau policy. Native typed getter delegate sang object getter hoặc policy/provider reentry có thể đi qua projection nhiều lần. Chưa có trace tái hiện trên thiết bị. | Năm getter có guard xuyên native + projection, finally khôi phục trạng thái cũ kể cả exception. Receiver có precise lifetime. Nested reads dùng native và outer read project một lần. |
| P1 / Medium, control-flow defect | KVC/subscript gọi `objectForKey:` trong catch rồi fallback `%orig` khi lời gọi đó throw. Native failure có thể bị nuốt và đổi thành một lời gọi native khác. | Chỉ bắt lỗi optional key preparation. Routed native exception propagate, không retry KVC/subscript original. Giữ KVC nil → original, subscript nil → nil. |
| P1 / Medium, defensive fallback | String getters trả trực tiếp provider result mà không kiểm tra nonempty. Collection đã có nil fallback; string chưa có. | Tất cả projection trả native khi UUID nil/empty. NSUUID/data vẫn validate bằng NSUUID; string nonempty giữ raw spelling cũ, không tự siết validation. |
| P1 / Medium, potential malformed graph | Recursion không có cycle/depth guard. Standard defaults property lists không có cycle, nhưng subclass/custom hook hoặc malformed result có thể trả graph ngoài contract. | Active-path pointer-identity set và giới hạn 128 container levels. Cycle/deep result trả toàn bộ native graph, không publish partial projection; shared DAG không bị coi là cycle. Đây là thay đổi có chủ đích với graph bất thường/quá sâu. |
| P2 / Medium, repeated source work | Mỗi dictionary node gọi UUID provider, có thể kéo theo rootful manager/file/fallback I/O và UUID khác nhau giữa các node. | Resolve/copy candidate một lần cho projection, truyền xuyên graph. RootHide policy helper vẫn thực hiện captured-presence check riêng, vì vậy không tuyên bố toàn operation chỉ có một helper invocation trên RootHide. |
| P2 / Low, hot-path work | Mọi native read đều chuẩn bị scope trước khi biết key/value có cần projection; key matcher tạo arrays và ghép tối đa 12 suffix strings mỗi lần; top-level UUID matcher dùng regex. | Key/type/value fast exits trước scope/provider; constant NSString pointer tables cho exact/suffix matching; fixed 32/36-character ASCII scanner cho top-level UUID. Lowercase conversion vẫn có; nested lowercase regex policy giữ nguyên. Relative saving low cho scanner, có thể moderate khi loại được rootful source I/O hoặc nhiều dictionary nodes; chưa benchmark. |
| P2 / Low, surface / diagnostics | URL getter chỉ `%orig`; per-read logs không đổi output nhưng thêm hot-path work. Bốn setter đã compile-disabled. | Retire URL hook và getter debug logs; bỏ disabled setters, không bật write interception. Ctor init log và source fallback logs giữ nguyên. |
| P1 / Medium, potential exceptional lifetime | Optional projection/traversal có nhiều temporary collections, inputs và provider objects. Plain ARC không mặc nhiên cung cấp cleanup cho mọi throwing scope. | Named source/copy/enumerator slots (không có hidden fast-enumeration root), receiver pinning và finally cleanup ở adapters/projector/traversal/pure wrappers; selected weak graph/pool-drain oracle. Không suy ra mọi compiler temporary đã được chứng minh không leak. |

## Contract giữ lại

- Constructor, bốn observer registrations, callback invalidation, process/scope policy helper và UUID source helper giữ text-identical với baseline. RootHide captured operation/absence policy, rootful manager → device IDs → sidecar → persistent fallback precedence không đổi.
- RootHide synchronous cold bootstrap / iOS 15.8.8 AIDA64 fix, ElleKit dependency, package/Makefile/other hooks/source writers không đổi. Shared helpers thay đổi áp dụng cho cả rootful và RootHide.
- Năm typed getters vẫn native-first, cùng selectors và input key; KVC/subscript vẫn dispatch `objectForKey:` cho UUID key như trước. Không fabricate selector/implementation, thêm setter hay can thiệp URL output.
- Top-level exact UUID 32/36 chars chấp nhận cả hai case. Nested dictionary giữ regex lowercase substring và hex dài hơn tám ký tự; bare array strings vẫn không rewrite. Không đồng nhất hai policy chỉ để làm code đẹp.
- Dictionary/array mutable contract, cloning khi đã project, unrelated values, raw UUID string spelling và 16-byte conversion giữ nguyên. Candidate được copy trước traversal để caller không sửa projected output qua mutable candidate alias.
- Không thêm cache/queue/lock/timer, không memoize defaults theo key hoặc dùng generation khác authority. Work vẫn chạy trên caller thread.

## Kiểm chứng

`scripts/test_user_defaults_boundaries.py` extract đúng helpers và bảy getter bodies, chỉ chuyển method declarations / `%orig` thành C adapter/native facade cho fixture Foundation. `tests/PXUserDefaultsBoundaryTests.m` kiểm tra:

- Native count/throw/TLS, disabled và security reads, nil/empty/provider/policy failure, unrelated key fast path; native delegation và policy/provider reentry.
- KVC/subscript exception và nil routing; string/NSUUID/data/collection type, immutable/mutable outputs, nested legacy grammar, shared DAG/cycle/depth và frozen mutable candidate.
- Pure UUID scanner đối chiếu baseline regex, vị trí nonhex, exact key/suffix matrix và malformed helper inputs.
- Selected exceptional collection graph/receiver/enumerator lifetime ở capacity và mid-enumeration faults sau autorelease pool drain. Facade dùng controlled providers/native methods, không phải actual NSUserDefaults or Logos runtime.

CI enroll bốn compile/run pairs: rootful/RootHide × plain ARC/ARC exception cleanup tại `-O0`; link real `PXP1AFilters.m` với Foundation. Trên Windows chỉ kiểm tra extraction/CHECK macro arity và capture recipes, chưa chạy compiler/native binary. 20 negative source controls bị reject; constructor/source helpers và unrelated DeviceModel/Pasteboard helpers đối chiếu baseline giữ nguyên.

Local regression: **77/78 Python suites và 4/4 Node suites pass**. Suite Keychain retirement còn lỗi baseline Git Bash `mkdir /c/Users/ADMIN: Permission denied` (4 failures, 1 error, 1 skip); không sửa unrelated migration để làm gate xanh. P3 **84/84**; source hardening và RootHide build/package static gates pass. `git diff --check` sạch. Native Foundation/Logos/Theos và device acceptance của batch này vẫn cần CI/thiết bị.

## Giới hạn / phần còn lại

Rootful provider vẫn có synchronous file reads, unchecked persistent fallback write và mutable manager/source authority; batch này chỉ giảm số lần gọi, chưa đổi pipeline hoặc bảo đảm source atomicity. RootHide captured policy/source helpers được giữ nguyên bằng source checks, facade không chứng minh device injection. Callback cleanup/unload, overridden/custom native delegation ngoài fixture, mutation trong lúc collection enumeration, cross-thread manager changes và private implementation compatibility vẫn cần evidence riêng. Traversal thêm identity-set và explicit-enumerator allocation overhead theo graph/depth; immutable collections vẫn clone, breadth chưa giới hạn và nested regex vẫn có cost. Không tuyên bố performance win tổng thể hoặc chuyển rollout khỏi H5S-partial; full movement/profiling/release acceptance còn mở.
